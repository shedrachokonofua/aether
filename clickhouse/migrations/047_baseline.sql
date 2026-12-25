-- +goose NO TRANSACTION
-- +goose Up
-- Adopt 01–47 in place. Never replay historical DDL, data rewrites or
-- backfills. Refuse a partial catalog, a pre-40 estate or a changed ledger.
-- Inventory covers every declared object through 47 except the retired
-- estate_scan.services. Check the inputs of the forward MVs separately.
SELECT throwIf(count() != 232, 'incomplete schema at baseline 47')
FROM system.tables
WHERE concat(database, '.', name) IN (
    'aether.alert_counters_gauge', 'aether.alert_counters_gauge_mv', 'aether.alert_counters_sum',
    'aether.alert_counters_sum_mv', 'aether.alert_log_heartbeat', 'aether.alert_log_heartbeat_mv',
    'aether.alert_log_hits', 'aether.alert_log_hits_mv', 'aether.alert_log_hits_talos_mv',
    'aether.alert_metric_heartbeat', 'aether.alert_metric_heartbeat_gauge_mv', 'aether.alert_metric_heartbeat_sum_mv',
    'aether.alert_metrics_gauge', 'aether.alert_metrics_gauge_mv', 'aether.alert_metrics_sum',
    'aether.alert_metrics_sum_mv', 'aether.host_auth_events', 'aether.host_auth_events_mv',
    'aether.host_log_heartbeat', 'aether.host_log_heartbeat_mv', 'aether.k8s_flow_ingest',
    'aether.k8s_flows', 'aether.k8s_flows_hubble_mv', 'aether.k8s_flows_ztunnel_mv',
    'aether.namespace_contract', 'aether.proxmox_kernel_events', 'aether.proxmox_kernel_events_mv',
    'aether.router_fw_events', 'aether.router_fw_events_mv', 'aether.tailnet_attributed_conn',
    'aether.tailnet_flow_ingest', 'aether.tailnet_flow_logs', 'aether.tailnet_flow_logs_mv',
    'aether.tailnet_flow_peer_first_seen', 'aether.tailnet_flow_peer_first_seen_mv', 'aether.tailnet_gateway_flows',
    'aether.tailnet_gateway_flows_mv', 'aether.tailnet_node_addresses', 'aether.tailnet_node_addresses_mv',
    'aether.talos_kmsg_last_seen', 'aether.talos_kmsg_last_seen_mv', 'aether.tetragon_policy_minute',
    'aether.tetragon_policy_minute_mv', 'argos.detector_checkpoint_current', 'argos.detector_checkpoint_history',
    'argos.detector_runs', 'argos.detector_runs_current', 'argos.feedback',
    'argos.finding_evidence', 'argos.finding_evidence_current', 'argos.findings',
    'argos.findings_current', 'argos.network_pair_features', 'argos.network_pair_features_current',
    'argos.schema_migrations', 'estate_scan.assets', 'estate_scan.findings',
    'estate_scan.inventory_names', 'estate_scan.inventory_observations', 'estate_scan.probe_aggregates',
    'estate_scan.scan_runs', 'estate_scan.schema_migrations', 'estate_scan.service_observations',
    'estate_scan.stage_artifacts', 'estate_updates.declared', 'estate_updates.observations',
    'estate_updates.pipeline_events', 'estate_updates.policy', 'estate_updates.status_current',
    'estate_updates.upstream', 'estate_updates.vulnerabilities', 'metatron.abusech_ioc_dict',
    'metatron.cloud_ip_ranges_dict', 'metatron.crypto_posture', 'metatron.ct_cert_discoveries',
    'metatron.data_classes', 'metatron.device_sessions', 'metatron.dict_abusech_ioc',
    'metatron.dict_cloud_ip_ranges', 'metatron.dict_doh_providers', 'metatron.dict_firehol',
    'metatron.dict_ieee_oui', 'metatron.dict_ipinfo_asn', 'metatron.dict_ja4db',
    'metatron.dict_kev_epss', 'metatron.dict_spamhaus_drop', 'metatron.dict_tor_exits',
    'metatron.dict_tranco_top1m', 'metatron.doh_providers_dict', 'metatron.firehol_dict',
    'metatron.identity_history', 'metatron.ieee_oui_dict', 'metatron.ipinfo_asn_dict',
    'metatron.ja4db_dict', 'metatron.kev_epss_dict', 'metatron.permissions_receipts',
    'metatron.purple_scorecard', 'metatron.rewind_source_checkpoints', 'metatron.sbom_blobs',
    'metatron.sbom_snapshots', 'metatron.spamhaus_drop_dict', 'metatron.tailscale_devices_dict',
    'metatron.tailscale_devices_history', 'metatron.tor_exits_dict', 'metatron.tranco_top1m_dict',
    'metatron.triage_ledger', 'metatron.v_canary_hits', 'metatron.v_ct_cert_discoveries_recent',
    'metatron.v_macos_endpoint_events', 'metatron.v_pqc_hndl_queue', 'metatron.v_pqc_regressions',
    'metatron.v_pqc_signing_queue', 'metatron.v_pqc_wire_ssh_classical', 'metatron.v_pqc_wire_summary',
    'metatron.v_pqc_wire_tls_classical', 'metatron.v_pqc_wire_x509_classical', 'metatron.v_rewind_coverage',
    'metatron.v_sbom_latest', 'metatron.v_tailscale_classical_fallback', 'metatron.v_tailscale_devices_current',
    'network.address_declared', 'network.address_declared_current', 'network.address_identity',
    'network.identity', 'network.ingest', 'network.mac_first_seen',
    'network.mac_first_seen_mv', 'network.mac_ip_history', 'network.mac_ip_history_mv',
    'network.neighbor_sightings_hourly', 'network.neighbor_sightings_hourly_mv', 'network.observation_last_seen',
    'network.observation_last_seen_mv', 'network.observations', 'network.observations_gigahub_mv',
    'network.observations_mv', 'network.observations_qss_mv', 'network.oui_vendor',
    'network.router_config_declared', 'network.router_config_snapshots', 'network.router_config_snapshots_mv',
    'otel.clickhouse_error_counts', 'otel.clickhouse_query_summary', 'otel.clickhouse_server_errors',
    'otel.dns_querylog_minute', 'otel.dns_querylog_minute_mv', 'otel.grafana_alert_state_history',
    'otel.grafana_alert_state_history_mv', 'otel.hyperdx_sessions', 'otel.k8s_entity_events',
    'otel.k8s_entity_events_mv', 'otel.k8s_entity_intervals', 'otel.k8s_entity_intervals_mv',
    'otel.k8s_entity_intervals_state', 'otel.openbao_audit', 'otel.openbao_audit_mv',
    'otel.openbao_audit_v2', 'otel.openbao_audit_v2_mv', 'otel.otel_logs',
    'otel.otel_metrics_exponential_histogram', 'otel.otel_metrics_gauge', 'otel.otel_metrics_histogram',
    'otel.otel_metrics_sum', 'otel.otel_metrics_summary', 'otel.otel_traces',
    'otel.profile_coverage_census_minute', 'otel.profile_cpu_by_workload', 'otel.profile_fleet_stacks',
    'otel.profile_kubelet_cpu', 'otel.profile_kubelet_paths', 'otel.profile_trace_stacks',
    'otel_private.otel_profile_cpu_by_workload_1m', 'otel_private.otel_profile_cpu_by_workload_1m_mv', 'otel_private.otel_profile_fleet_stacks_5m',
    'otel_private.otel_profile_fleet_stacks_5m_mv', 'otel_private.otel_profiles', 'suricata.alert',
    'suricata.alert_by_src_hourly', 'suricata.alert_hourly', 'suricata.alert_mv',
    'suricata.anomaly', 'suricata.anomaly_mv', 'suricata.dns',
    'suricata.dns_mv', 'suricata.event_type_alert_mv', 'suricata.event_type_dns_mv',
    'suricata.event_type_flow_mv', 'suricata.event_type_hourly', 'suricata.event_type_http_mv',
    'suricata.event_type_tls_mv', 'suricata.flow', 'suricata.flow_hourly',
    'suricata.flow_mv', 'suricata.http', 'suricata.http_mv',
    'suricata.ingest', 'suricata.tls', 'suricata.tls_mv',
    'zeek.arp', 'zeek.arp_mv', 'zeek.conn',
    'zeek.conn_hourly', 'zeek.conn_long', 'zeek.conn_long_mv',
    'zeek.conn_mv', 'zeek.dhcp', 'zeek.dhcp_mv',
    'zeek.dns', 'zeek.dns_hourly', 'zeek.dns_mv',
    'zeek.files', 'zeek.files_mv', 'zeek.http',
    'zeek.http_mv', 'zeek.ingest', 'zeek.ja4d_mv',
    'zeek.mdns', 'zeek.mdns_mv', 'zeek.notice',
    'zeek.notice_mv', 'zeek.ssdp', 'zeek.ssdp_mv',
    'zeek.ssh', 'zeek.ssh_mv', 'zeek.ssl',
    'zeek.ssl_mv', 'zeek.vpn_tunnel', 'zeek.vpn_tunnel_mv',
    'zeek.weird', 'zeek.weird_mv', 'zeek.x509',
    'zeek.x509_mv'
);

SELECT throwIf(count() != 0, 'legacy estate_scan.services still present')
FROM system.tables WHERE database = 'estate_scan' AND name = 'services';

SELECT throwIf(count() != 3, 'missing ingestion views')
FROM system.tables
WHERE engine = 'MaterializedView'
  AND (database, name) IN (('suricata', 'alert_mv'), ('suricata', 'http_mv'), ('zeek', 'ssh_mv'));

SELECT throwIf(count() != 4, 'missing ingestion columns')
FROM system.columns
WHERE (database, table, name) IN (
    ('suricata', 'ingest', 'LogAttributes'), ('zeek', 'ingest', 'LogAttributes'),
    ('suricata', 'alert', 'community_id'), ('zeek', 'ssh', 'community_id')
);

SELECT throwIf(count() != 1 OR countIf(checksum =
    '5a060cb54b1103bda813d3ea71f3449cfb2826f081bb59d182f0efcef081e209') != 1,
    'argos ledger missing or changed')
FROM argos.schema_migrations WHERE migration_id = '001_initial';

SELECT throwIf(count() != 4 OR uniqExact(migration_id) != 4 OR
    countIf((migration_id, checksum) IN (
        ('001_initial', '9f30271fabf0c5c5e3e3b2fb87017c65f79beaf64c0b9c4aaff2534648713615'),
        ('002_inventory', '4cac77802aa0cb87d10f58fb257c6a675ccd6409e553b78da99895c9c211329d'),
        ('003_service_observations', '963d8528b846a1a201f0dcf21b7d31e505589050da517f9caff1b2fe3f203091'),
        ('004_drop_legacy_services', '95bb8e389051200187798411fdc1262b43a8f8726e42df51faa064ee9cdfdf2e')
    )) != 4, 'estate_scan ledger missing or changed')
FROM estate_scan.schema_migrations
WHERE migration_id IN ('001_initial', '002_inventory', '003_service_observations', '004_drop_legacy_services');
