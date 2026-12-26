-- +goose NO TRANSACTION
-- +goose Up
-- Forward, retry-safe replacement of aether.tailnet_attributed_conn so it
-- produces identical results on IPv4 and IPv6 Zeek address columns.
--
-- The admin subnet router (tsadmin0 on the home gateway) masquerades tailnet
-- clients to 10.0.2.2, so zeek.conn shows routed admin-tailnet connections as
-- coming from 10.0.2.2. The gateway flow log (aether.tailnet_gateway_flows)
-- records the pre-NAT source and keeps the source port, so (destination,
-- destination port, source port) within 60 s pairs the two.
--
-- Normalize Zeek address columns with replaceRegexpOne(toString(...), '^::ffff:', '')
-- so IPv4-mapped IPv6 values (::ffff:10.0.5.7) match gateway Dst strings
-- (10.0.5.7) and the 10.0.2.2 source filter while native IPv6 addresses keep
-- their text. id_resp_h is emitted in that normalized text form.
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
        any(replaceRegexpOne(toString(z.id_resp_h), '^::ffff:', '')) AS id_resp_h,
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
        ON replaceRegexpOne(toString(z.id_resp_h), '^::ffff:', '') = g.Dst AND z.id_resp_p = g.DPort AND z.id_orig_p = g.SPort
    WHERE z.Timestamp >= {from:DateTime64(3)}
      AND z.Timestamp <= {to:DateTime64(3)}
      AND replaceRegexpOne(toString(z.id_orig_h), '^::ffff:', '') = '10.0.2.2'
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
