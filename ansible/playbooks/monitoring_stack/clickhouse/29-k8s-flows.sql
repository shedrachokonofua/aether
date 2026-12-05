-- Kubernetes pod connections, aggregated per minute.
--
-- Two sources feed aether.k8s_flows. Neither is stored raw.
--
-- 1. Cilium Hubble (every pod, meshed or not). The Hubble dynamic exporter in
--    tofu/home/kubernetes/cilium.tf writes one JSON line per new TCP
--    connection (SYN, not a reply), per non-reply UDP flow event and per
--    dropped packet on every node; the node OTel collector tails the file and
--    ships the lines with resource attribute log.source=k8s_flows. The central
--    collector routes them to this Null-engine ingest table (nix/hosts/niobe/monitoring-stack/collector.nix,
--    same pattern as zeek.ingest) and the view below aggregates them. Hubble
--    sees every connection once per observation point, so a connection is
--    counted where it is delivered: TO_ENDPOINT when the destination is a pod,
--    the source node otherwise (world, remote-node, host, kube-apiserver).
--    Hubble carries no byte counts, so BytesSent/BytesRecv stay 0.
--
-- 2. ztunnel access logs, already in otel.otel_logs. For a connection between
--    two Istio ambient workloads Hubble only sees the HBONE tunnel (destination
--    port 15008 on the peer pod): the real peers, but not the real port. The
--    ztunnel line "connection complete" ... direction="inbound" carries the
--    real destination port (dst.hbone_addr), both workloads and byte counts.
--    The hubble view drops port 15008; the ztunnel view adds those
--    connections back with their real port. Mesh peers only: a client outside
--    the mesh (the gateway) reaches a meshed pod in plaintext, which Hubble sees
--    with the real port.
--
-- Flows counts new TCP connections exactly. For UDP it counts flow events (a
-- new flow plus Cilium's periodic refresh), so read it as activity, not as a
-- datagram count. For DROPPED rows it counts dropped-packet events.
--
-- Pod IPs are not stored (they change on every restart); SrcIP/DstIP are set
-- only for non-pod peers. Workload is the owning controller's name where
-- Cilium knows one, else the pod name (bare pods, jobs).
--
-- Retention: 90 days, so monthly jobs still show up when a policy is written.
-- Measured on 2026-12-04: a few hundred aggregated rows per minute, about
-- 20 MB/day, placed on the 2 TB telemetry volume.
--
-- The views run on every insert into their source table and use only
-- non-throwing functions: a failing view would fail the insert itself.
CREATE DATABASE IF NOT EXISTS aether;

-- Insert surface of the OTel ClickHouse exporter (same as zeek.ingest).
CREATE TABLE IF NOT EXISTS aether.k8s_flow_ingest (
    Timestamp DateTime64(9),
    TimestampTime DateTime DEFAULT toDateTime(Timestamp),
    TraceId String,
    SpanId String,
    TraceFlags UInt8,
    SeverityText LowCardinality(String),
    SeverityNumber UInt8,
    ServiceName LowCardinality(String),
    Body String,
    ResourceSchemaUrl LowCardinality(String),
    ResourceAttributes Map(LowCardinality(String), String),
    ScopeSchemaUrl LowCardinality(String),
    ScopeName String,
    ScopeVersion LowCardinality(String),
    ScopeAttributes Map(LowCardinality(String), String),
    LogAttributes Map(LowCardinality(String), String),
    EventName String
) ENGINE = Null;

CREATE TABLE IF NOT EXISTS aether.k8s_flows (
    `Minute` DateTime CODEC(Delta(4), ZSTD(1)),
    `Source` LowCardinality(String) COMMENT 'hubble | ztunnel',
    `SrcKind` LowCardinality(String) COMMENT 'pod | host | remote-node | kube-apiserver | ingress | health | world | other',
    `SrcNamespace` LowCardinality(String) COMMENT 'Empty unless SrcKind = pod',
    `SrcWorkload` LowCardinality(String),
    `SrcIP` String COMMENT 'Only for non-pod peers',
    `DstKind` LowCardinality(String),
    `DstNamespace` LowCardinality(String),
    `DstWorkload` LowCardinality(String),
    `DstIP` String COMMENT 'Only for non-pod peers',
    `DstName` String COMMENT 'DNS name Hubble resolved for DstIP, when it knows one',
    `Proto` LowCardinality(String) COMMENT 'tcp | udp | icmp | other',
    `DPort` UInt16,
    `Verdict` LowCardinality(String) COMMENT 'FORWARDED | DROPPED | REDIRECTED | ...',
    `DropReason` LowCardinality(String) COMMENT 'Only for DROPPED, e.g. POLICY_DENIED',
    `Flows` UInt64 COMMENT 'See the header: connections for TCP, flow events for UDP, dropped packets for DROPPED',
    `BytesSent` UInt64 COMMENT 'ztunnel only: client to server',
    `BytesRecv` UInt64 COMMENT 'ztunnel only: server to client',
    INDEX idx_src_ns SrcNamespace TYPE set(256) GRANULARITY 4
)
ENGINE = SummingMergeTree((Flows, BytesSent, BytesRecv))
PARTITION BY toDate(Minute)
ORDER BY (DstNamespace, SrcNamespace, Minute, DstWorkload, SrcWorkload, DPort, Proto, Verdict, DropReason, Source, SrcKind, DstKind, SrcIP, DstIP, DstName)
TTL Minute + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1, storage_policy = 'telemetry';

-- CREATE ... IF NOT EXISTS never changes an existing table, so reconcile the TTL.
ALTER TABLE aether.k8s_flows MODIFY TTL Minute + INTERVAL 90 DAY;

-- Hubble flows. Cilium reserved identities: 1 host, 2 world, 6 remote-node,
-- 7 kube-apiserver, 8 ingress, 9 health; local CIDR identities (>= 16777216)
-- are addresses outside the cluster.
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.k8s_flows_hubble_mv
TO aether.k8s_flows AS
WITH
    JSONExtractString(Body, 'flow', 'verdict') AS verdict,
    JSONExtractString(Body, 'flow', 'trace_observation_point') AS obs,
    JSONExtractString(Body, 'flow', 'source', 'namespace') AS src_ns,
    JSONExtractString(Body, 'flow', 'destination', 'namespace') AS dst_ns,
    JSONExtractUInt(Body, 'flow', 'source', 'identity') AS src_id,
    JSONExtractUInt(Body, 'flow', 'destination', 'identity') AS dst_id,
    multiIf(
        JSONHas(Body, 'flow', 'l4', 'TCP'), 'tcp',
        JSONHas(Body, 'flow', 'l4', 'UDP'), 'udp',
        JSONHas(Body, 'flow', 'l4', 'ICMPv4') OR JSONHas(Body, 'flow', 'l4', 'ICMPv6'), 'icmp',
        'other') AS proto,
    toUInt16(if(proto = 'tcp',
        JSONExtractUInt(Body, 'flow', 'l4', 'TCP', 'destination_port'),
        JSONExtractUInt(Body, 'flow', 'l4', 'UDP', 'destination_port'))) AS dport
SELECT
    toStartOfMinute(coalesce(
        parseDateTimeBestEffortOrNull(JSONExtractString(Body, 'flow', 'time')),
        toDateTime(Timestamp))) AS Minute,
    'hubble' AS Source,
    multiIf(src_ns != '', 'pod', src_id = 1, 'host', src_id = 6, 'remote-node', src_id = 7, 'kube-apiserver',
            src_id = 8, 'ingress', src_id = 9, 'health', src_id = 2 OR src_id >= 16777216, 'world', 'other') AS SrcKind,
    src_ns AS SrcNamespace,
    if(src_ns = '', '', coalesce(
        nullIf(JSONExtractString(Body, 'flow', 'source', 'workloads', 1, 'name'), ''),
        JSONExtractString(Body, 'flow', 'source', 'pod_name'))) AS SrcWorkload,
    if(src_ns = '', JSONExtractString(Body, 'flow', 'IP', 'source'), '') AS SrcIP,
    multiIf(dst_ns != '', 'pod', dst_id = 1, 'host', dst_id = 6, 'remote-node', dst_id = 7, 'kube-apiserver',
            dst_id = 8, 'ingress', dst_id = 9, 'health', dst_id = 2 OR dst_id >= 16777216, 'world', 'other') AS DstKind,
    dst_ns AS DstNamespace,
    if(dst_ns = '', '', coalesce(
        nullIf(JSONExtractString(Body, 'flow', 'destination', 'workloads', 1, 'name'), ''),
        JSONExtractString(Body, 'flow', 'destination', 'pod_name'))) AS DstWorkload,
    if(dst_ns = '', JSONExtractString(Body, 'flow', 'IP', 'destination'), '') AS DstIP,
    if(dst_ns = '', JSONExtractString(Body, 'flow', 'destination_names', 1), '') AS DstName,
    proto AS Proto,
    dport AS DPort,
    verdict AS Verdict,
    JSONExtractString(Body, 'flow', 'drop_reason_desc') AS DropReason,
    count() AS Flows,
    toUInt64(0) AS BytesSent,
    toUInt64(0) AS BytesRecv
FROM aether.k8s_flow_ingest
WHERE verdict != ''
  AND dport != 15008
  AND (verdict = 'DROPPED' OR (
        NOT JSONExtractBool(Body, 'flow', 'is_reply')
        AND (proto != 'tcp' OR JSONExtractBool(Body, 'flow', 'l4', 'TCP', 'flags', 'SYN'))
        AND (dst_ns = '' OR obs = 'TO_ENDPOINT')))
GROUP BY Minute, Source, SrcKind, SrcNamespace, SrcWorkload, SrcIP, DstKind, DstNamespace, DstWorkload,
         DstIP, DstName, Proto, DPort, Verdict, DropReason;

-- ztunnel: connections between two ambient workloads, with the real port and
-- byte counts. Counted once, on the destination side.
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.k8s_flows_ztunnel_mv
TO aether.k8s_flows AS
WITH
    extract(Body, 'src\\.namespace="([^"]*)"') AS src_ns,
    extract(Body, 'dst\\.namespace="([^"]*)"') AS dst_ns
SELECT
    toStartOfMinute(toDateTime(Timestamp)) AS Minute,
    'ztunnel' AS Source,
    'pod' AS SrcKind,
    src_ns AS SrcNamespace,
    replaceRegexpOne(extract(Body, 'src\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS SrcWorkload,
    '' AS SrcIP,
    'pod' AS DstKind,
    dst_ns AS DstNamespace,
    replaceRegexpOne(extract(Body, 'dst\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS DstWorkload,
    '' AS DstIP,
    '' AS DstName,
    'tcp' AS Proto,
    toUInt16OrZero(coalesce(
        nullIf(extract(Body, 'dst\\.hbone_addr=\\S+:(\\d+)'), ''),
        extract(Body, 'dst\\.addr=\\S+:(\\d+)'))) AS DPort,
    'FORWARDED' AS Verdict,
    '' AS DropReason,
    count() AS Flows,
    sum(toUInt64OrZero(extract(Body, 'bytes_sent=(\\d+)'))) AS BytesSent,
    sum(toUInt64OrZero(extract(Body, 'bytes_recv=(\\d+)'))) AS BytesRecv
FROM otel.otel_logs
WHERE position(ServiceName, 'istio-system/ztunnel-') = 1
  AND position(Body, 'connection complete') > 0
  AND position(Body, 'direction="inbound"') > 0
  AND src_ns != ''
  AND dst_ns != ''
GROUP BY Minute, Source, SrcKind, SrcNamespace, SrcWorkload, SrcIP, DstKind, DstNamespace, DstWorkload,
         DstIP, DstName, Proto, DPort, Verdict, DropReason;
