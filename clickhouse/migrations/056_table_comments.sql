-- +goose NO TRANSACTION
-- +goose Up
-- Concise catalog comments on core queryable tables and views so humans and
-- agents can discover ClickHouse telemetry live from system.tables instead of
-- maintaining duplicate hardcoded guides or full-scanning otel.otel_logs.
-- All statements are metadata-only, idempotent MODIFY COMMENT updates.

ALTER TABLE otel.otel_logs MODIFY COMMENT 'Raw OTel logs (120d). Bound Timestamp and filter by ServiceName or a materialized Kubernetes field. Use hasToken(lower(Body), word) for indexed token searches.';
ALTER TABLE otel.otel_traces MODIFY COMMENT 'OTel spans (30d). Filter by ServiceName, SpanName and Timestamp. Match TraceId to otel_logs.TraceId or profile_trace_stacks.trace_id.';
ALTER TABLE otel.otel_metrics_gauge MODIFY COMMENT 'OTel gauges (30d). Sort key starts with ServiceName, MetricName, toStartOfHour(TimeUnix).';
ALTER TABLE otel.otel_metrics_sum MODIFY COMMENT 'OTel sums and counters (30d). Sort key starts with ServiceName, MetricName, toStartOfHour(TimeUnix).';
ALTER TABLE otel.otel_metrics_histogram MODIFY COMMENT 'OTel histograms (30d). Sort key starts with ServiceName, MetricName, toStartOfHour(TimeUnix).';
ALTER TABLE otel.profile_coverage_census_minute MODIFY COMMENT 'Sanitized per-minute continuous CPU profiling coverage by node, cluster, pod UID, container, and trace-link counts.';
ALTER TABLE otel.profile_cpu_by_workload MODIFY COMMENT 'Sanitized per-minute CPU profile rollup by node, namespace, workload, container, and service. Prefer over raw profiling.';
ALTER TABLE otel.profile_fleet_stacks MODIFY COMMENT 'Sanitized 5m symbolicated CPU call-stack hotspots across the fleet (7d). Start here for CPU spike root cause.';
ALTER TABLE otel.profile_kubelet_cpu MODIFY COMMENT 'Sanitized kubelet CPU profile rollup for host/node-level control-plane overhead.';
ALTER TABLE otel.profile_kubelet_paths MODIFY COMMENT 'Sanitized symbolicated kubelet hot call paths.';
ALTER TABLE otel.profile_trace_stacks MODIFY COMMENT 'Per-minute CPU call paths with a nonempty trace_id. Match trace_id to otel.otel_traces.TraceId for a trace-level breakdown.';
ALTER TABLE otel.grafana_alert_state_history MODIFY COMMENT 'Grafana alert state transitions (90d). Sorted by rule_uid, fingerprint, Timestamp. Prefer over SQL replays of alert rules.';
ALTER TABLE otel.clickhouse_query_summary MODIFY COMMENT 'ClickHouse query log with normalized query text, tables, duration, bytes read and exception details. Filter by event_time and user.';
ALTER TABLE otel.clickhouse_server_errors MODIFY COMMENT 'ClickHouse server warnings and errors with event_time, logger_name, truncated message and query_id.';
ALTER TABLE otel.clickhouse_error_counts MODIFY COMMENT 'ClickHouse error counts by code with event_time, last_error_time and a truncated last_error_message.';
ALTER TABLE otel.k8s_entity_events MODIFY COMMENT 'Kubernetes entity lifecycle events (30d). Sorted by entity_type, entity_id, Timestamp.';
ALTER TABLE otel.k8s_entity_intervals MODIFY COMMENT 'Derived Kubernetes entity lifetime intervals view built from k8s_entity_intervals_state.';
ALTER TABLE otel.openbao_audit_v2 MODIFY COMMENT 'Structured OpenBao audit log (Timestamp, auth_display_name, path). Prefer over legacy openbao_audit.';
ALTER TABLE otel.dns_querylog_minute MODIFY COMMENT 'Per-minute DNS query log rollup keyed by (ServiceName, minute).';

ALTER TABLE aether.k8s_flows MODIFY COMMENT 'Per-minute pod and node network flows (90d) from Hubble and inbound HBONE ztunnel. Sort key starts with DstNamespace, SrcNamespace, Minute.';
ALTER TABLE aether.tetragon_policy_minute MODIFY COMMENT 'Per-minute Tetragon runtime security policy event rollup. Prefer over scanning otel.otel_logs.';
ALTER TABLE aether.tailnet_flow_logs MODIFY COMMENT 'Tailscale flow log records (90d). Sort key starts with NodeId, TrafficType, WindowStart, Proto.';
ALTER TABLE aether.tailnet_attributed_conn MODIFY COMMENT 'Parameterized view of gateway flows matched to Zeek connections within 60 seconds. Supply from and to timestamps. Supports IPv4 and IPv6.';
ALTER TABLE aether.tailnet_gateway_flows MODIFY COMMENT 'Tailnet gateway flow records. Sorted by Src, Dst, DPort, Timestamp.';
ALTER TABLE aether.host_auth_events MODIFY COMMENT 'Host SSH/PAM authentication events. Sorted by Host, Kind, Timestamp.';
ALTER TABLE aether.proxmox_kernel_events MODIFY COMMENT 'Proxmox kernel/host log events. Sorted by ServiceName, Timestamp.';
ALTER TABLE aether.router_fw_events MODIFY COMMENT 'Router firewall events. Sorted by Action, InIf, OutIf, Timestamp.';
ALTER TABLE aether.cloudtrail_events MODIFY COMMENT 'Cloud audit events from AWS, GCP and OCI via Vigil. Use FINAL for one row per event_id before background merges finish.';
ALTER TABLE aether.vigil_audit_arrivals MODIFY COMMENT 'Vigil audit event arrival ledger. Sorted by Provider, ArrivedAt, Collector, EventId.';
ALTER TABLE aether.namespace_contract MODIFY COMMENT 'Derived view of expected Kubernetes namespace replica/contract state for alerting.';
ALTER TABLE aether.alert_metrics_gauge MODIFY COMMENT 'Compact alert-backing gauge metric slices. Cheaper than scanning otel.otel_metrics_gauge.';
ALTER TABLE aether.alert_metrics_sum MODIFY COMMENT 'Compact alert-backing sum metric slices. Cheaper than scanning otel.otel_metrics_sum.';
ALTER TABLE aether.alert_counters_gauge MODIFY COMMENT 'Compact alert-backing gauge counter slices.';
ALTER TABLE aether.alert_counters_sum MODIFY COMMENT 'Compact alert-backing sum counter slices.';
ALTER TABLE aether.alert_log_hits MODIFY COMMENT 'Pre-matched alert log hit rows keyed by (Kind, Timestamp). Prefer over scanning otel.otel_logs.';

ALTER TABLE zeek.conn MODIFY COMMENT 'Zeek network connections (90d). Sorted by Timestamp, id_orig_h.';
ALTER TABLE zeek.conn_long MODIFY COMMENT 'Zeek long-lived network connections. Sorted by Timestamp, id_orig_h, id_resp_h.';
ALTER TABLE zeek.dns MODIFY COMMENT 'Zeek DNS queries and answers (90d). Sorted by Timestamp, query.';
ALTER TABLE zeek.http MODIFY COMMENT 'Zeek HTTP requests (90d). Sorted by Timestamp, host.';
ALTER TABLE zeek.ssl MODIFY COMMENT 'Zeek TLS/SSL handshakes with PQC enrichment (90d). Sorted by Timestamp, server_name.';
ALTER TABLE zeek.ssh MODIFY COMMENT 'Zeek SSH sessions with PQC enrichment (90d). Sorted by Timestamp, id_orig_h.';
ALTER TABLE zeek.files MODIFY COMMENT 'Zeek observed file transfers and hashes (90d). Sorted by Timestamp, md5.';
ALTER TABLE zeek.weird MODIFY COMMENT 'Zeek protocol anomalies (90d). Sorted by Timestamp, name.';
ALTER TABLE zeek.notice MODIFY COMMENT 'Zeek notice alerts (90d). Sorted by Timestamp, note.';
ALTER TABLE zeek.arp MODIFY COMMENT 'Zeek ARP observations. Sorted by Timestamp, orig_h, src_mac.';
ALTER TABLE zeek.dhcp MODIFY COMMENT 'Zeek DHCP leases. Sorted by Timestamp, mac, client_addr.';
ALTER TABLE zeek.x509 MODIFY COMMENT 'Zeek observed X.509 certificates. Sorted by Timestamp, fingerprint.';
ALTER TABLE zeek.vpn_tunnel MODIFY COMMENT 'Zeek observed VPN tunnel traffic. Sorted by Timestamp, vpn_proto, id_orig_h.';

ALTER TABLE suricata.alert MODIFY COMMENT 'Suricata IDS alerts. Sorted by Timestamp, alert_severity, src_ip.';
ALTER TABLE suricata.anomaly MODIFY COMMENT 'Suricata protocol anomalies. Sorted by Timestamp, anomaly_type.';
ALTER TABLE suricata.dns MODIFY COMMENT 'Suricata DNS events. Sorted by Timestamp, dns_rrname.';
ALTER TABLE suricata.flow MODIFY COMMENT 'Suricata flow records. Sorted by Timestamp, src_ip.';
ALTER TABLE suricata.http MODIFY COMMENT 'Suricata masked HTTP events. Sorted by Timestamp, http_hostname.';
ALTER TABLE suricata.tls MODIFY COMMENT 'Suricata TLS events with PQC enrichment. Sorted by Timestamp, tls_sni.';

ALTER TABLE estate_updates.status_current MODIFY COMMENT 'Current declared vs observed software/image version status view across estate hosts and apps.';
