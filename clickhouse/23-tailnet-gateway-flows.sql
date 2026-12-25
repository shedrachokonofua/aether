-- New connections arriving from the tailnet, as seen on the home gateway
-- before it rewrites their source address.
--
-- home_gateway_stack/tailnet-flow-log installs a log-only nftables rule on the
-- gateway's two Tailscale interfaces. Each new connection writes one kernel
-- line, shipped by the VM agent with LogAttributes['syslog.identifier'] =
-- 'kernel' and the message as Body:
--   TSFLOW IN=tsadmin0 OUT= MAC= SRC=100.101.102.103 DST=10.0.3.19 LEN=60 ...
--   PROTO=TCP SPT=51514 DPT=443 ...
-- The rule sits in prerouting, so OUT= is always empty; Dst says where the
-- connection was going. Src is the tailnet device (100.64.0.0/10, or
-- fd7a:115c:a1e0::/48 for IPv6).
--
-- The view runs on every insert into otel.otel_logs and uses only non-throwing
-- functions: a failing view would fail the insert itself.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.tailnet_gateway_flows (
    `Timestamp` DateTime64(3) CODEC(Delta(8), ZSTD(1)),
    `Gateway` LowCardinality(String) COMMENT 'Host that logged the line',
    `InIf` LowCardinality(String) COMMENT 'tsadmin0 (admin subnet router) | tailscale0 (shared node)',
    `Src` String COMMENT 'Tailnet address of the device that opened the connection',
    `Dst` String,
    `Proto` LowCardinality(String),
    `SPort` UInt16,
    `DPort` UInt16
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (Src, Dst, DPort, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 400 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.tailnet_gateway_flows_mv
TO aether.tailnet_gateway_flows AS
SELECT
    toDateTime64(Timestamp, 3) AS Timestamp,
    ServiceName AS Gateway,
    extract(Body, 'TSFLOW IN=(\\S*) ') AS InIf,
    extract(Body, ' SRC=(\\S+) ') AS Src,
    extract(Body, ' DST=(\\S+) ') AS Dst,
    extract(Body, ' PROTO=(\\S+)') AS Proto,
    toUInt16OrZero(extract(Body, ' SPT=(\\d+)')) AS SPort,
    toUInt16OrZero(extract(Body, ' DPT=(\\d+)')) AS DPort
FROM otel.otel_logs
WHERE position(ServiceName, '/') = 0
  AND position(Body, 'TSFLOW IN=') > 0
  AND LogAttributes['syslog.identifier'] = 'kernel';
