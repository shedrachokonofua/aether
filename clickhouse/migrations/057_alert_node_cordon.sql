-- +goose NO TRANSACTION
-- +goose Up
-- Admit kube_node_spec_unschedulable from kube-state-metrics into
-- aether.alert_metrics_gauge so capacity-amd64-large-slot can ignore cordoned
-- nodes (Value = 0 uncordoned, Value = 1 cordoned). The existing mapFilter key
-- list already keeps Attributes['node']; no resource label is required.
-- Derived from clickhouse/36-alert-metric-slices.sql because no migration in
-- 047-056 modifies aether.alert_metrics_gauge_mv.
-- Future replacements of this view must retain kube_node_spec_unschedulable
-- alongside all prior columns, expressions, predicates, source, and destination.
-- No destination schema change, bootstrap replay, or historical backfill.

-- Guard against unexpected live predecessor drift before replacing the view.
-- Accept only the exact ClickHouse catalog definition of the verified
-- predecessor (36-alert-metric-slices.sql) or the identical intended result
-- after an interrupted ALTER.
SELECT throwIf(
    (
        SELECT count()
        FROM system.tables
        WHERE database = 'aether'
          AND name = 'alert_metrics_gauge_mv'
          AND engine = 'MaterializedView'
          AND create_table_query IN (
              'CREATE MATERIALIZED VIEW aether.alert_metrics_gauge_mv TO aether.alert_metrics_gauge (`ServiceName` LowCardinality(String), `MetricName` String, `ResourceAttributes` Map(LowCardinality(String), String), `Attributes` Map(LowCardinality(String), String), `TimeUnix` DateTime64(9), `Value` Float64) AS SELECT ServiceName, MetricName, mapFilter((k, v) -> (k = ''service.instance.id''), ResourceAttributes) AS ResourceAttributes, mapFilter((k, v) -> ((MetricName IN (''trivy_vulnerability_id'', ''kube_replicaset_spec_replicas'')) OR (k IN (''namespace'', ''deployment'', ''replicaset'', ''owner_kind'', ''owner_name'', ''job_name'', ''reason'', ''cronjob'', ''uid'', ''phase'', ''node'', ''resource'', ''container'', ''pod'', ''mountpoint'', ''device'', ''fstype'', ''probe_hostname'', ''probe_namespace'', ''probe_exposure'', ''exported_job'', ''host_name'', ''cluster'', ''vm_id'', ''id'', ''name'', ''label_aether_shdr_ch_tier'', ''label_aether_shdr_ch_owner'', ''label_aether_shdr_ch_backup'', ''label_aether_shdr_ch_criticality'', ''label_aether_shdr_ch_exposure''))), Attributes) AS Attributes, TimeUnix, Value FROM otel.otel_metrics_gauge WHERE (MetricName IN (''kube_namespace_labels'', ''kube_deployment_spec_replicas'', ''kube_deployment_status_replicas_ready'', ''kube_replicaset_spec_replicas'', ''kube_replicaset_status_ready_replicas'', ''kube_replicaset_owner'', ''kube_job_status_failed'', ''kube_job_owner'', ''kube_job_status_start_time'', ''kube_cronjob_status_last_successful_time'', ''kube_cronjob_next_schedule_time'', ''kube_pod_status_phase'', ''kube_pod_info'', ''kube_pod_container_resource_requests'', ''kube_pod_init_container_resource_requests'', ''kube_node_status_allocatable'', ''kube_pod_container_status_last_terminated_exitcode'', ''kube_pod_container_status_last_terminated_timestamp'', ''kube_pod_container_status_ready'', ''kube_pod_init_container_status_ready'', ''node_memory_MemAvailable_bytes'', ''node_memory_MemTotal_bytes'', ''node_filesystem_avail_bytes'', ''node_filesystem_size_bytes'', ''pve_up'', ''pve_guest_info'', ''pve_cpu_usage_ratio'', ''pbs_snapshot_vm_last_timestamp'', ''barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp'', ''barman_cloud_cloudnative_pg_io_last_available_backup_timestamp'', ''probe_success'', ''probe_ssl_earliest_cert_expiry'', ''jellyfin_up'')) OR ((MetricName = ''up'') AND (ServiceName IN (''gigahub-exporter'', ''qss-exporter'', ''vyos-exporter'', ''unifi'', ''ceph''))) OR ((MetricName = ''container_memory_rss'') AND ((Attributes[''namespace'']) = ''system'') AND startsWith(Attributes[''pod''], ''csi-nfs-node-'') AND ((Attributes[''container'']) = ''nfs'')) OR ((MetricName = ''trivy_vulnerability_id'') AND (ServiceName = ''trivy-operator'') AND ((Attributes[''severity'']) = ''Critical'') AND ((Attributes[''fixed_version'']) != ''''))',
              'CREATE MATERIALIZED VIEW aether.alert_metrics_gauge_mv TO aether.alert_metrics_gauge (`ServiceName` LowCardinality(String), `MetricName` String, `ResourceAttributes` Map(LowCardinality(String), String), `Attributes` Map(LowCardinality(String), String), `TimeUnix` DateTime64(9), `Value` Float64) AS SELECT ServiceName, MetricName, mapFilter((k, v) -> (k = ''service.instance.id''), ResourceAttributes) AS ResourceAttributes, mapFilter((k, v) -> ((MetricName IN (''trivy_vulnerability_id'', ''kube_replicaset_spec_replicas'')) OR (k IN (''namespace'', ''deployment'', ''replicaset'', ''owner_kind'', ''owner_name'', ''job_name'', ''reason'', ''cronjob'', ''uid'', ''phase'', ''node'', ''resource'', ''container'', ''pod'', ''mountpoint'', ''device'', ''fstype'', ''probe_hostname'', ''probe_namespace'', ''probe_exposure'', ''exported_job'', ''host_name'', ''cluster'', ''vm_id'', ''id'', ''name'', ''label_aether_shdr_ch_tier'', ''label_aether_shdr_ch_owner'', ''label_aether_shdr_ch_backup'', ''label_aether_shdr_ch_criticality'', ''label_aether_shdr_ch_exposure''))), Attributes) AS Attributes, TimeUnix, Value FROM otel.otel_metrics_gauge WHERE (MetricName IN (''kube_namespace_labels'', ''kube_deployment_spec_replicas'', ''kube_deployment_status_replicas_ready'', ''kube_replicaset_spec_replicas'', ''kube_replicaset_status_ready_replicas'', ''kube_replicaset_owner'', ''kube_job_status_failed'', ''kube_job_owner'', ''kube_job_status_start_time'', ''kube_cronjob_status_last_successful_time'', ''kube_cronjob_next_schedule_time'', ''kube_pod_status_phase'', ''kube_pod_info'', ''kube_pod_container_resource_requests'', ''kube_pod_init_container_resource_requests'', ''kube_node_status_allocatable'', ''kube_node_spec_unschedulable'', ''kube_pod_container_status_last_terminated_exitcode'', ''kube_pod_container_status_last_terminated_timestamp'', ''kube_pod_container_status_ready'', ''kube_pod_init_container_status_ready'', ''node_memory_MemAvailable_bytes'', ''node_memory_MemTotal_bytes'', ''node_filesystem_avail_bytes'', ''node_filesystem_size_bytes'', ''pve_up'', ''pve_guest_info'', ''pve_cpu_usage_ratio'', ''pbs_snapshot_vm_last_timestamp'', ''barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp'', ''barman_cloud_cloudnative_pg_io_last_available_backup_timestamp'', ''probe_success'', ''probe_ssl_earliest_cert_expiry'', ''jellyfin_up'')) OR ((MetricName = ''up'') AND (ServiceName IN (''gigahub-exporter'', ''qss-exporter'', ''vyos-exporter'', ''unifi'', ''ceph''))) OR ((MetricName = ''container_memory_rss'') AND ((Attributes[''namespace'']) = ''system'') AND startsWith(Attributes[''pod''], ''csi-nfs-node-'') AND ((Attributes[''container'']) = ''nfs'')) OR ((MetricName = ''trivy_vulnerability_id'') AND (ServiceName = ''trivy-operator'') AND ((Attributes[''severity'']) = ''Critical'') AND ((Attributes[''fixed_version'']) != ''''))'
          )
    ) != 1,
    'unexpected live aether.alert_metrics_gauge_mv definition before migration 057'
);

ALTER TABLE aether.alert_metrics_gauge_mv MODIFY QUERY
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
        'kube_node_status_allocatable', 'kube_node_spec_unschedulable',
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

-- Verify the resulting ClickHouse catalog definition exactly.
SELECT throwIf(
    (
        SELECT count()
        FROM system.tables
        WHERE database = 'aether'
          AND name = 'alert_metrics_gauge_mv'
          AND engine = 'MaterializedView'
          AND create_table_query = 'CREATE MATERIALIZED VIEW aether.alert_metrics_gauge_mv TO aether.alert_metrics_gauge (`ServiceName` LowCardinality(String), `MetricName` String, `ResourceAttributes` Map(LowCardinality(String), String), `Attributes` Map(LowCardinality(String), String), `TimeUnix` DateTime64(9), `Value` Float64) AS SELECT ServiceName, MetricName, mapFilter((k, v) -> (k = ''service.instance.id''), ResourceAttributes) AS ResourceAttributes, mapFilter((k, v) -> ((MetricName IN (''trivy_vulnerability_id'', ''kube_replicaset_spec_replicas'')) OR (k IN (''namespace'', ''deployment'', ''replicaset'', ''owner_kind'', ''owner_name'', ''job_name'', ''reason'', ''cronjob'', ''uid'', ''phase'', ''node'', ''resource'', ''container'', ''pod'', ''mountpoint'', ''device'', ''fstype'', ''probe_hostname'', ''probe_namespace'', ''probe_exposure'', ''exported_job'', ''host_name'', ''cluster'', ''vm_id'', ''id'', ''name'', ''label_aether_shdr_ch_tier'', ''label_aether_shdr_ch_owner'', ''label_aether_shdr_ch_backup'', ''label_aether_shdr_ch_criticality'', ''label_aether_shdr_ch_exposure''))), Attributes) AS Attributes, TimeUnix, Value FROM otel.otel_metrics_gauge WHERE (MetricName IN (''kube_namespace_labels'', ''kube_deployment_spec_replicas'', ''kube_deployment_status_replicas_ready'', ''kube_replicaset_spec_replicas'', ''kube_replicaset_status_ready_replicas'', ''kube_replicaset_owner'', ''kube_job_status_failed'', ''kube_job_owner'', ''kube_job_status_start_time'', ''kube_cronjob_status_last_successful_time'', ''kube_cronjob_next_schedule_time'', ''kube_pod_status_phase'', ''kube_pod_info'', ''kube_pod_container_resource_requests'', ''kube_pod_init_container_resource_requests'', ''kube_node_status_allocatable'', ''kube_node_spec_unschedulable'', ''kube_pod_container_status_last_terminated_exitcode'', ''kube_pod_container_status_last_terminated_timestamp'', ''kube_pod_container_status_ready'', ''kube_pod_init_container_status_ready'', ''node_memory_MemAvailable_bytes'', ''node_memory_MemTotal_bytes'', ''node_filesystem_avail_bytes'', ''node_filesystem_size_bytes'', ''pve_up'', ''pve_guest_info'', ''pve_cpu_usage_ratio'', ''pbs_snapshot_vm_last_timestamp'', ''barman_cloud_cloudnative_pg_io_last_failed_backup_timestamp'', ''barman_cloud_cloudnative_pg_io_last_available_backup_timestamp'', ''probe_success'', ''probe_ssl_earliest_cert_expiry'', ''jellyfin_up'')) OR ((MetricName = ''up'') AND (ServiceName IN (''gigahub-exporter'', ''qss-exporter'', ''vyos-exporter'', ''unifi'', ''ceph''))) OR ((MetricName = ''container_memory_rss'') AND ((Attributes[''namespace'']) = ''system'') AND startsWith(Attributes[''pod''], ''csi-nfs-node-'') AND ((Attributes[''container'']) = ''nfs'')) OR ((MetricName = ''trivy_vulnerability_id'') AND (ServiceName = ''trivy-operator'') AND ((Attributes[''severity'']) = ''Critical'') AND ((Attributes[''fixed_version'']) != ''''))'
    ) != 1,
    'aether.alert_metrics_gauge_mv did not match expected definition after migration 057'
);
