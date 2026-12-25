-- Metric rows the minute-by-minute alert rules read, kept at insert time in
-- small tables ordered by (MetricName, TimeUnix) (2026-12-08, ClickHouse
-- read-volume work).
--
-- otel.otel_metrics_{gauge,sum} are ordered by (ServiceName, MetricName,
-- toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix), so a rule that
-- asks for the last 5 minutes of a metric still reads the whole current hour
-- of it, with every attribute and resource attribute of every row. These
-- tables hold the same rows (one row per raw row, nothing aggregated) for
-- the metrics those rules use, with the maps cut down to the keys the rules
-- read, so a 5-minute window reads 5 minutes of a few narrow columns.
--
-- Because the rows are the raw rows, a rule keeps its SQL and only changes
-- its FROM: argMax, count(), avg() and "has this source gone quiet" answers
-- are the same, for any window boundary. That holds while each rule that
-- reads a table
--   * filters on MetricName values the view keeps, with predicates that
--     imply the view's extra per-metric predicates below, and
--   * reads only Attributes / ResourceAttributes keys the view keeps, and
--     never the whole map (no GROUP BY Attributes), except for the two
--     metrics that keep the whole Attributes map.
-- When a rule gains a metric or a key, add it here first (and backfill).
--
-- Rules reading these tables: tofu/home/kubernetes/grafana/alerting/rules/
--   infra-hosts.yml    vm-high-memory, vm-root-disk-space-low,
--                      vm-hostmetrics-missing, host-high-memory, vm-high-cpu,
--                      disk-space-low, ceph-exporter-down
--   infra-k8s.yml      k8s-replicaset-not-ready, k8s-cronjob-failing,
--                      db-backup-job-failed, db-backup-never-succeeded,
--                      db-backup-stale, cnpg-last-backup-failed,
--                      backup-stale, talos-oom-sweep-detected,
--                      nfs-csi-plugin-memory-growth
--   capacity.yml       capacity-amd64-large-slot, capacity-amd64-cpu-requests,
--                      capacity-neo-memory-headroom, capacity-workload-disk-free
--   infra-services.yml tls-cert-expiring-soon,
--                      tls-short-lived-cert-renewal-stalled,
--                      probe-failed-internal, probe-failed-public, jellyfin-down
--   infra-security.yml trivy-critical-vulns-exposed
--   network.yml        network-exporter-scrape-down, network-exporters-absent,
--                      vpn-sidecar-down
-- and the aether.namespace_contract view (38-namespace-contract-view.sql),
-- which every tier-routed rule joins.
--
-- One day kept (daily partitions, so one to two days on disk); the longest
-- rule window is 2 hours. The views run on every insert into the raw tables
-- and use only non-throwing functions: a failing view would fail the insert.
-- They see only rows inserted after they exist; the one-time backfill is at
-- the end of this file.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.alert_metrics_gauge (
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    ResourceAttributes Map(LowCardinality(String), String) COMMENT 'service.instance.id only' CODEC(ZSTD(1)),
    Attributes Map(LowCardinality(String), String) COMMENT 'keys the rules read; whole map for trivy_vulnerability_id and kube_replicaset_spec_replicas' CODEC(ZSTD(1)),
    TimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    Value Float64 CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toDate(TimeUnix)
ORDER BY (MetricName, TimeUnix)
TTL toDateTime(TimeUnix) + INTERVAL 1 DAY
SETTINGS ttl_only_drop_parts = 1, index_granularity = 1024;

-- Per-metric extra predicates are the rules' own: `up` only for the five
-- exporters whose up series the rules read (network-exporter-*,
-- ceph-exporter-down), container_memory_rss only for the csi-nfs plugin
-- container (nfs-csi-plugin-memory-growth), trivy_vulnerability_id only for
-- fixable criticals (trivy-critical-vulns-exposed). Every other metric keeps
-- all of its rows, from every ServiceName, so rules that look for a missing
-- or new source still see every source.
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_metrics_gauge_mv
TO aether.alert_metrics_gauge AS
SELECT
    ServiceName,
    MetricName,
    mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
    mapFilter((k, v) -> MetricName IN ('trivy_vulnerability_id', 'kube_replicaset_spec_replicas')
        OR k IN ('namespace', 'deployment', 'replicaset', 'owner_kind', 'owner_name', 'job_name', 'reason',
                 'cronjob', 'uid', 'phase', 'node', 'resource', 'container', 'pod', 'mountpoint', 'device',
                 'fstype', 'probe_hostname', 'probe_namespace', 'probe_exposure', 'exported_job', 'host_name',
                 'cluster', 'vm_id', 'id', 'name',
                 'label_aether_shdr_ch_tier', 'label_aether_shdr_ch_owner', 'label_aether_shdr_ch_backup',
                 'label_aether_shdr_ch_criticality', 'label_aether_shdr_ch_exposure'), Attributes) AS Attributes,
    TimeUnix,
    Value
FROM otel.otel_metrics_gauge
WHERE MetricName IN (
        -- kube-state-metrics
        'kube_namespace_labels',
        'kube_deployment_spec_replicas', 'kube_deployment_status_replicas_ready',
        'kube_replicaset_spec_replicas', 'kube_replicaset_status_ready_replicas', 'kube_replicaset_owner',
        'kube_job_status_failed', 'kube_job_owner', 'kube_job_status_start_time',
        'kube_cronjob_status_last_successful_time', 'kube_cronjob_next_schedule_time',
        'kube_pod_status_phase', 'kube_pod_info',
        'kube_pod_container_resource_requests', 'kube_pod_init_container_resource_requests',
        'kube_node_status_allocatable',
        'kube_pod_container_status_last_terminated_exitcode', 'kube_pod_container_status_last_terminated_timestamp',
        'kube_pod_container_status_ready', 'kube_pod_init_container_status_ready',
        -- node-exporter (cluster nodes and Proxmox hosts)
        'node_memory_MemAvailable_bytes', 'node_memory_MemTotal_bytes',
        'node_filesystem_avail_bytes', 'node_filesystem_size_bytes',
        -- Proxmox, PBS, CNPG, blackbox, exporters
        'pve_up', 'pve_guest_info', 'pve_cpu_usage_ratio', 'pbs_snapshot_vm_last_timestamp',
        'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp',
        'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp',
        'probe_success', 'probe_ssl_earliest_cert_expiry', 'jellyfin_up')
   OR (MetricName = 'up' AND ServiceName IN ('gigahub-exporter', 'qss-exporter', 'vyos-exporter', 'unifi', 'ceph'))
   OR (MetricName = 'container_memory_rss' AND Attributes['namespace'] = 'system'
       AND startsWith(Attributes['pod'], 'csi-nfs-node-') AND Attributes['container'] = 'nfs')
   OR (MetricName = 'trivy_vulnerability_id' AND ServiceName = 'trivy-operator'
       AND Attributes['severity'] = 'Critical' AND Attributes['fixed_version'] != '');

-- Host metrics from the VMs' OTel hostmetrics receiver (otel_metrics_sum):
-- root filesystem rows (vm-root-disk-space-low, vm-hostmetrics-missing) and
-- memory rows (vm-high-memory). The predicates are the rules' shared ones;
-- every host keeps its rows.
CREATE TABLE IF NOT EXISTS aether.alert_metrics_sum (
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    Attributes Map(LowCardinality(String), String) COMMENT 'host_name, exported_job, mountpoint, state, type' CODEC(ZSTD(1)),
    TimeUnix DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    Value Float64 CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toDate(TimeUnix)
ORDER BY (MetricName, TimeUnix)
TTL toDateTime(TimeUnix) + INTERVAL 1 DAY
SETTINGS ttl_only_drop_parts = 1, index_granularity = 1024;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_metrics_sum_mv
TO aether.alert_metrics_sum AS
SELECT
    ServiceName,
    MetricName,
    mapFilter((k, v) -> k IN ('host_name', 'exported_job', 'mountpoint', 'state', 'type'), Attributes) AS Attributes,
    TimeUnix,
    Value
FROM otel.otel_metrics_sum
WHERE Attributes['host_name'] != ''
  AND ((MetricName = 'system.filesystem.usage' AND Attributes['mountpoint'] = '/'
        AND Attributes['type'] NOT IN ('tmpfs', 'overlay', 'squashfs')
        AND Attributes['state'] IN ('used', 'free', 'reserved'))
       OR MetricName = 'system.memory.usage');

-- One-time backfill, run by hand once right after the views above exist and
-- before the rules switch to these tables. The views only see rows inserted
-- after they were created, so this copies the rows before that, bounded by
-- the longest rule window plus margin (3 h gauge, 2 h sum). The upper bound
-- is the view's creation time: rows stamped before it but inserted after it
-- (seconds of scrape-to-insert lag) land twice, which no argMax/max rule
-- notices and which leaves the count() windows within an hour.
--
-- INSERT INTO aether.alert_metrics_gauge
-- SELECT * FROM (
-- SELECT
--     ServiceName,
--     MetricName,
--     mapFilter((k, v) -> k = 'service.instance.id', ResourceAttributes) AS ResourceAttributes,
--     mapFilter((k, v) -> MetricName IN ('trivy_vulnerability_id', 'kube_replicaset_spec_replicas')
--         OR k IN ('namespace', 'deployment', 'replicaset', 'owner_kind', 'owner_name', 'job_name', 'reason',
--                  'cronjob', 'uid', 'phase', 'node', 'resource', 'container', 'pod', 'mountpoint', 'device',
--                  'fstype', 'probe_hostname', 'probe_namespace', 'probe_exposure', 'exported_job', 'host_name',
--                  'cluster', 'vm_id', 'id', 'name',
--                  'label_aether_shdr_ch_tier', 'label_aether_shdr_ch_owner', 'label_aether_shdr_ch_backup',
--                  'label_aether_shdr_ch_criticality', 'label_aether_shdr_ch_exposure'), Attributes) AS Attributes,
--     TimeUnix,
--     Value
-- FROM otel.otel_metrics_gauge
-- WHERE MetricName IN (
--         -- kube-state-metrics
--         'kube_namespace_labels',
--         'kube_deployment_spec_replicas', 'kube_deployment_status_replicas_ready',
--         'kube_replicaset_spec_replicas', 'kube_replicaset_status_ready_replicas', 'kube_replicaset_owner',
--         'kube_job_status_failed', 'kube_job_owner', 'kube_job_status_start_time',
--         'kube_cronjob_status_last_successful_time', 'kube_cronjob_next_schedule_time',
--         'kube_pod_status_phase', 'kube_pod_info',
--         'kube_pod_container_resource_requests', 'kube_pod_init_container_resource_requests',
--         'kube_node_status_allocatable',
--         'kube_pod_container_status_last_terminated_exitcode', 'kube_pod_container_status_last_terminated_timestamp',
--         'kube_pod_container_status_ready', 'kube_pod_init_container_status_ready',
--         -- node-exporter (cluster nodes and Proxmox hosts)
--         'node_memory_MemAvailable_bytes', 'node_memory_MemTotal_bytes',
--         'node_filesystem_avail_bytes', 'node_filesystem_size_bytes',
--         -- Proxmox, PBS, CNPG, blackbox, exporters
--         'pve_up', 'pve_guest_info', 'pve_cpu_usage_ratio', 'pbs_snapshot_vm_last_timestamp',
--         'barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp',
--         'barman_cloud_cloudnative_pg_io_last_available_backup_timestamp',
--         'probe_success', 'probe_ssl_earliest_cert_expiry', 'jellyfin_up')
--    OR (MetricName = 'up' AND ServiceName IN ('gigahub-exporter', 'qss-exporter', 'vyos-exporter', 'unifi', 'ceph'))
--    OR (MetricName = 'container_memory_rss' AND Attributes['namespace'] = 'system'
--        AND startsWith(Attributes['pod'], 'csi-nfs-node-') AND Attributes['container'] = 'nfs')
--    OR (MetricName = 'trivy_vulnerability_id' AND ServiceName = 'trivy-operator'
--        AND Attributes['severity'] = 'Critical' AND Attributes['fixed_version'] != '')
-- )
-- WHERE TimeUnix > now() - INTERVAL 3 HOUR
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_metrics_gauge_mv');
--
-- INSERT INTO aether.alert_metrics_sum
-- SELECT * FROM (
-- SELECT
--     ServiceName,
--     MetricName,
--     mapFilter((k, v) -> k IN ('host_name', 'exported_job', 'mountpoint', 'state', 'type'), Attributes) AS Attributes,
--     TimeUnix,
--     Value
-- FROM otel.otel_metrics_sum
-- WHERE Attributes['host_name'] != ''
--   AND ((MetricName = 'system.filesystem.usage' AND Attributes['mountpoint'] = '/'
--         AND Attributes['type'] NOT IN ('tmpfs', 'overlay', 'squashfs')
--         AND Attributes['state'] IN ('used', 'free', 'reserved'))
--        OR MetricName = 'system.memory.usage')
-- )
-- WHERE TimeUnix > now() - INTERVAL 2 HOUR
--   AND TimeUnix < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_metrics_sum_mv');
