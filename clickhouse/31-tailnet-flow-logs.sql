-- Tailscale network flow logs, one row per flow, plus the views built on them.
--
-- vigil's tailscale.flow_logs collector (~/projects/vigil, docs/schema.md
-- §tailscale.flow_logs) reads GET /api/v2/tailnet/{tailnet}/logging/network
-- every 5 minutes and ships one OTLP log record per (node log entry, traffic
-- type, up to 256 flows) with resource attribute log.source=tailnet_flow_logs.
-- The central collector routes those to the Null-engine ingest table below
-- (nix/hosts/niobe/monitoring-stack/collector.nix, same pattern as
-- aether.k8s_flow_ingest); nothing reaches otel.otel_logs. Body:
--   {"node_id": "n…CNTRL", "node_name": "host.tailnet.ts.net",
--    "node_tags": ["tag:x"], "node_addresses": ["100.x.y.z", "fd7a:…"],
--    "logged": "<rfc3339>", "start": "<rfc3339>", "end": "<rfc3339>",
--    "traffic": "virtual|subnet|exit|physical",
--    "flows": [{"proto": "tcp", "src": "100.x.y.z:51514", "dst": "10.0.3.19:443",
--               "txPkts": 1, "txBytes": 2, "rxPkts": 3, "rxBytes": 4}]}
-- Traffic types (Tailscale KB 1219): virtual = tailnet to tailnet; subnet =
-- through a subnet router; exit = through an exit node (no proto/src/dst
-- unless exit-node destination logging is on); physical = the underlay path
-- (src is the peer's tailnet IP with port 0, dst its public endpoint).
--
-- Each node reports its own counters, so a tailnet-to-tailnet connection
-- shows up once per end. Counters are per reporting window (start/end), not
-- per connection lifetime: sum TxBytes over windows for totals.
--
-- Volume, measured 2026-12-05 before the feed existed: the admin subnet
-- router alone sees about 26k new tailnet connections a day
-- (aether.tailnet_gateway_flows, InIf = tsadmin0). Flow logs add one row per
-- active connection per reporting window per node, so expect a few hundred
-- thousand rows a day; check with the verification query in docs/tailscale.md
-- once it runs. 90 days on the telemetry volume.
--
-- The views run on every insert into their source table and use only
-- non-throwing functions: a failing view would fail the insert itself.
CREATE DATABASE IF NOT EXISTS aether;

-- Insert surface of the OTel ClickHouse exporter (same as zeek.ingest).
CREATE TABLE IF NOT EXISTS aether.tailnet_flow_ingest (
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

-- ReplacingMergeTree on the whole flow identity: a slice vigil exported but
-- could not commit is read again on the next run, and the copy collapses on
-- merge. Use FINAL (or GROUP BY the key) where exact byte counts matter.
CREATE TABLE IF NOT EXISTS aether.tailnet_flow_logs (
    `Logged` DateTime64(3) COMMENT 'When the Tailscale log service recorded the entry' CODEC(Delta(8), ZSTD(1)),
    `WindowStart` DateTime64(3) COMMENT 'Start of the reporting window, node clock' CODEC(Delta(8), ZSTD(1)),
    `WindowEnd` DateTime64(3) CODEC(Delta(8), ZSTD(1)),
    `NodeId` LowCardinality(String) COMMENT 'Stable node ID of the device that reported the flow',
    `NodeName` LowCardinality(String) COMMENT 'MagicDNS name at collection time; empty if the device list did not have it',
    `NodeTags` Array(LowCardinality(String)),
    `TrafficType` LowCardinality(String) COMMENT 'virtual | subnet | exit | physical',
    `Proto` LowCardinality(String) COMMENT 'tcp | udp | icmp | ipv6-icmp | ...; empty for exit traffic without destination logging',
    `SrcIP` String,
    `SPort` UInt16,
    `DstIP` String,
    `DPort` UInt16,
    `TxPkts` UInt64,
    `TxBytes` UInt64,
    `RxPkts` UInt64,
    `RxBytes` UInt64,
    INDEX idx_dst DstIP TYPE bloom_filter(0.01) GRANULARITY 4,
    INDEX idx_src SrcIP TYPE bloom_filter(0.01) GRANULARITY 4
)
ENGINE = ReplacingMergeTree
PARTITION BY toDate(WindowStart)
ORDER BY (NodeId, TrafficType, WindowStart, Proto, SrcIP, SPort, DstIP, DPort, WindowEnd)
TTL toDateTime(WindowStart) + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1, storage_policy = 'telemetry';

-- CREATE ... IF NOT EXISTS never changes an existing table, so reconcile the TTL.
ALTER TABLE aether.tailnet_flow_logs MODIFY TTL toDateTime(WindowStart) + INTERVAL 90 DAY;

-- addr:port -> addr. IPv4 "a.b.c.d:p", IPv6 "[x::y]:p"; anything else -> ''.
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.tailnet_flow_logs_mv
TO aether.tailnet_flow_logs AS
WITH
    JSONExtractString(f, 'src') AS src,
    JSONExtractString(f, 'dst') AS dst
SELECT
    coalesce(parseDateTime64BestEffortOrNull(JSONExtractString(Body, 'logged'), 3), toDateTime64(Timestamp, 3)) AS Logged,
    coalesce(parseDateTime64BestEffortOrNull(JSONExtractString(Body, 'start'), 3), toDateTime64(Timestamp, 3)) AS WindowStart,
    coalesce(parseDateTime64BestEffortOrNull(JSONExtractString(Body, 'end'), 3), toDateTime64(Timestamp, 3)) AS WindowEnd,
    JSONExtractString(Body, 'node_id') AS NodeId,
    JSONExtractString(Body, 'node_name') AS NodeName,
    JSONExtract(Body, 'node_tags', 'Array(String)') AS NodeTags,
    JSONExtractString(Body, 'traffic') AS TrafficType,
    JSONExtractString(f, 'proto') AS Proto,
    extract(src, '^\\[?([^\\[\\]]*?)\\]?:\\d+$') AS SrcIP,
    toUInt16OrZero(extract(src, ':(\\d+)$')) AS SPort,
    extract(dst, '^\\[?([^\\[\\]]*?)\\]?:\\d+$') AS DstIP,
    toUInt16OrZero(extract(dst, ':(\\d+)$')) AS DPort,
    JSONExtractUInt(f, 'txPkts') AS TxPkts,
    JSONExtractUInt(f, 'txBytes') AS TxBytes,
    JSONExtractUInt(f, 'rxPkts') AS RxPkts,
    JSONExtractUInt(f, 'rxBytes') AS RxBytes
FROM aether.tailnet_flow_ingest
ARRAY JOIN JSONExtractArrayRaw(Body, 'flows') AS f;

-- Tailnet address -> device, from the device list vigil attaches to every
-- record. Query with GROUP BY Address (argMax by LastSeen): parts merge lazily.
CREATE TABLE IF NOT EXISTS aether.tailnet_node_addresses (
    `Address` String,
    `NodeId` SimpleAggregateFunction(anyLast, String),
    `NodeName` SimpleAggregateFunction(anyLast, String),
    `FirstSeen` SimpleAggregateFunction(min, DateTime64(3)),
    `LastSeen` SimpleAggregateFunction(max, DateTime64(3))
)
ENGINE = AggregatingMergeTree
ORDER BY Address;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.tailnet_node_addresses_mv
TO aether.tailnet_node_addresses AS
SELECT
    address AS Address,
    anyLast(JSONExtractString(Body, 'node_id')) AS NodeId,
    anyLast(JSONExtractString(Body, 'node_name')) AS NodeName,
    min(toDateTime64(Timestamp, 3)) AS FirstSeen,
    max(toDateTime64(Timestamp, 3)) AS LastSeen
FROM aether.tailnet_flow_ingest
ARRAY JOIN JSONExtract(Body, 'node_addresses', 'Array(String)') AS address
WHERE address != '' AND JSONExtractString(Body, 'node_id') != ''
GROUP BY address;

-- First time each device talked to each destination address (virtual, subnet
-- and exit traffic; physical is the underlay and churns with NAT). Feeds the
-- cloud-audit-tailscale-new-destination alert. Keyed on Logged, not the
-- window start, so an entry that arrives late still counts as new when it
-- lands. Query with GROUP BY NodeId, DstIP.
CREATE TABLE IF NOT EXISTS aether.tailnet_flow_peer_first_seen (
    `NodeId` String,
    `DstIP` String,
    `NodeName` SimpleAggregateFunction(anyLast, String),
    `FirstSeen` SimpleAggregateFunction(min, DateTime64(3)),
    `LastSeen` SimpleAggregateFunction(max, DateTime64(3))
)
ENGINE = AggregatingMergeTree
ORDER BY (NodeId, DstIP);

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.tailnet_flow_peer_first_seen_mv
TO aether.tailnet_flow_peer_first_seen AS
SELECT
    NodeId,
    DstIP,
    anyLast(NodeName) AS NodeName,
    min(Logged) AS FirstSeen,
    max(Logged) AS LastSeen
FROM aether.tailnet_flow_logs
WHERE TrafficType IN ('virtual', 'subnet', 'exit') AND DstIP != '' AND NodeId != ''
GROUP BY NodeId, DstIP;

-- Who on the admin tailnet opened a connection Zeek saw.
--
-- The admin subnet router (tsadmin0 on the home gateway) masquerades tailnet
-- clients to 10.0.2.2, so zeek.conn shows every routed admin-tailnet
-- connection as coming from 10.0.2.2. The gateway's own flow log
-- (aether.tailnet_gateway_flows, 23-*.sql) saw the connection before the
-- rewrite, with the real 100.x source; masquerade keeps the source port, so
-- (destination, destination port, source port) within 60 s pairs the two.
-- Measured 2026-12-05 over one day: 98.6% of routed admin-tailnet flows
-- match. Device names come from aether.tailnet_node_addresses (empty until
-- vigil's flow-log feed has seen that address).
--
--   SELECT * FROM aether.tailnet_attributed_conn(
--       from = now64() - INTERVAL 1 HOUR, to = now64())
--
-- One row per zeek.conn uid; when several gateway lines fit (port reuse inside
-- the minute) the closest in time wins.
CREATE OR REPLACE VIEW aether.tailnet_attributed_conn AS
SELECT
    m.Timestamp AS Timestamp,
    m.uid AS uid,
    m.TailnetSrc AS TailnetSrc,
    dev.NodeName AS Device,
    dev.NodeId AS NodeId,
    m.id_orig_p AS id_orig_p,
    m.id_resp_h AS id_resp_h,
    m.id_resp_p AS id_resp_p,
    m.proto AS proto,
    m.service AS service,
    m.duration AS duration,
    m.orig_bytes AS orig_bytes,
    m.resp_bytes AS resp_bytes,
    m.conn_state AS conn_state,
    m.GatewaySkewMs AS GatewaySkewMs
FROM
(
    SELECT
        z.Timestamp AS Timestamp,
        z.uid AS uid,
        argMin(g.Src, abs(toUnixTimestamp64Milli(g.Timestamp) - toUnixTimestamp64Milli(toDateTime64(z.Timestamp, 3)))) AS TailnetSrc,
        min(abs(toUnixTimestamp64Milli(g.Timestamp) - toUnixTimestamp64Milli(toDateTime64(z.Timestamp, 3)))) AS GatewaySkewMs,
        any(z.id_orig_p) AS id_orig_p,
        any(z.id_resp_h) AS id_resp_h,
        any(z.id_resp_p) AS id_resp_p,
        any(z.proto) AS proto,
        any(z.service) AS service,
        any(z.duration) AS duration,
        any(z.orig_bytes) AS orig_bytes,
        any(z.resp_bytes) AS resp_bytes,
        any(z.conn_state) AS conn_state
    FROM zeek.conn AS z
    INNER JOIN
    (
        SELECT Timestamp, Src, Dst, SPort, DPort
        FROM aether.tailnet_gateway_flows
        WHERE InIf = 'tsadmin0'
          AND Timestamp >= {from:DateTime64(3)} - INTERVAL 60 SECOND
          AND Timestamp <= {to:DateTime64(3)} + INTERVAL 60 SECOND
    ) AS g
        ON toString(z.id_resp_h) = g.Dst AND z.id_resp_p = g.DPort AND z.id_orig_p = g.SPort
    WHERE z.Timestamp >= {from:DateTime64(3)}
      AND z.Timestamp <= {to:DateTime64(3)}
      AND z.id_orig_h = toIPv4('10.0.2.2')
      AND abs(toUnixTimestamp64Milli(g.Timestamp) - toUnixTimestamp64Milli(toDateTime64(z.Timestamp, 3))) <= 60000
    GROUP BY z.Timestamp, z.uid
) AS m
LEFT JOIN
(
    SELECT Address, argMax(NodeName, LastSeen) AS NodeName, argMax(NodeId, LastSeen) AS NodeId
    FROM aether.tailnet_node_addresses
    GROUP BY Address
) AS dev
    ON dev.Address = m.TailnetSrc;
