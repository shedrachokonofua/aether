-- Router firewall log lines as typed rows.
--
-- VyOS logs every packet that hits a zone policy's default drop, plus any rule
-- carrying `log`, to /var/log/messages (~430k lines a day on 2026-11-28). They
-- reach otel.otel_logs as raw text under ServiceName 'router'. This view parses
-- them at insert time so rules and dashboards read a small typed table.
--
-- Line shape (netfilter LOG):
--   ... kernel: [ipv4-NAM-MEDIA-to-TRUSTE-default-D]IN=eth1.5 OUT=eth1.2
--   MAC=<dst 6><src 6><ethertype> SRC=10.0.5.8 DST=10.0.2.2 ... PROTO=TCP
--   SPT=60496 DPT=443 ...
-- The bracket is family-hook-chain-rule-action. VyOS truncates the chain name
-- to fit the kernel's 29-character prefix ("MEDIA-to-TRUSTE"), so the zone pair
-- is read from InIf/OutIf, not from Chain. Action is D(rop), A(ccept),
-- R(eject).
--
-- The view runs on every insert into otel.otel_logs and uses only non-throwing
-- functions: a failing view would fail the insert itself.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.router_fw_events (
    `Timestamp` DateTime64(3) CODEC(Delta(8), ZSTD(1)),
    `Family` LowCardinality(String) COMMENT 'ipv4 | ipv6',
    `Hook` LowCardinality(String) COMMENT 'NAM (named chain), FWD, INP, OUT',
    `Chain` LowCardinality(String) COMMENT 'Chain name as logged; truncated by VyOS',
    `Rule` LowCardinality(String) COMMENT 'Rule number, or default for the chain default action',
    `Action` LowCardinality(String) COMMENT 'D | A | R',
    `InIf` LowCardinality(String),
    `OutIf` LowCardinality(String) COMMENT 'Empty when the packet was for the router itself',
    `Src` String COMMENT 'Source address as logged (IPv4 or IPv6)',
    `Dst` String,
    `Proto` LowCardinality(String),
    `SPort` UInt16,
    `DPort` UInt16,
    `SrcMac` String COMMENT 'Sender MAC on the ingress segment; empty on pppoe0 and tunnels'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (Action, InIf, OutIf, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 180 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.router_fw_events_mv
TO aether.router_fw_events AS
SELECT
    toDateTime64(Timestamp, 3) AS Timestamp,
    extract(Body, 'kernel: \\[(ipv[46])-') AS Family,
    extract(Body, 'kernel: \\[ipv[46]-([A-Z]+)-') AS Hook,
    extract(Body, 'kernel: \\[ipv[46]-[A-Z]+-(.+)-[^-\\]]+-[A-Z]\\]') AS Chain,
    extract(Body, 'kernel: \\[ipv[46]-[A-Z]+-.+-([^-\\]]+)-[A-Z]\\]') AS Rule,
    extract(Body, '-([A-Z])\\]IN=') AS Action,
    extract(Body, '\\]IN=(\\S*) ') AS InIf,
    extract(Body, ' OUT=(\\S*) ') AS OutIf,
    extract(Body, ' SRC=(\\S+) ') AS Src,
    extract(Body, ' DST=(\\S+) ') AS Dst,
    extract(Body, ' PROTO=(\\S+)') AS Proto,
    toUInt16OrZero(extract(Body, ' SPT=(\\d+)')) AS SPort,
    toUInt16OrZero(extract(Body, ' DPT=(\\d+)')) AS DPort,
    substring(extract(Body, ' MAC=(\\S*) '), 19, 17) AS SrcMac
FROM otel.otel_logs
WHERE ServiceName = 'router'
  AND position(Body, 'kernel: [ipv') > 0
  AND position(Body, ']IN=') > 0;
