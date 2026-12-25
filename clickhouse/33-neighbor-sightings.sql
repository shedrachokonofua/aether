-- Hourly rollup of router neighbour-table sightings per (interface, MAC),
-- kept at insert time, for the "New Device on MGMT" alert
-- (tofu/home/kubernetes/grafana/alerting/rules/network.yml,
-- uid network-mgmt-new-device).
--
-- network.observations is ordered by (source_type, observation_id), not by
-- time or interface, so "has this MAC ever been seen on eth0 before" read
-- the whole vyos_neighbor history (~25M rows, ~0.5 GB) every minute. This
-- table holds one row per interface, MAC and hour with the exact first and
-- last sighting, so the same question reads a few thousand rows.
--
-- first_seen / last_seen are exact timestamps (not hour-rounded), so a rule
-- can test "sighting before X" with min(first_seen) < X and "sighting after
-- Y" with max(last_seen) > Y without losing precision.
CREATE TABLE IF NOT EXISTS network.neighbor_sightings_hourly (
    interface LowCardinality(String),
    mac String,
    hour DateTime,
    first_seen SimpleAggregateFunction(min, DateTime64(3)),
    last_seen SimpleAggregateFunction(max, DateTime64(3)),
    first_ip AggregateFunction(argMin, Nullable(String), DateTime64(3)),
    hostname SimpleAggregateFunction(anyLast, Nullable(String))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(hour)
ORDER BY (interface, mac, hour);

CREATE MATERIALIZED VIEW IF NOT EXISTS network.neighbor_sightings_hourly_mv
TO network.neighbor_sightings_hourly AS
SELECT
    ifNull(interface, '') AS interface,
    ifNull(mac_address, '') AS mac,
    toStartOfHour(timestamp) AS hour,
    min(timestamp) AS first_seen,
    max(timestamp) AS last_seen,
    argMinState(ip_address, timestamp) AS first_ip,
    anyLast(hostname) AS hostname
FROM network.observations
WHERE source_type = 'vyos_neighbor' AND ifNull(mac_address, '') != ''
GROUP BY interface, mac, hour;
