-- One answer to "who is this address": network.identity.
--
--   SELECT dictGet('network.identity', 'label', toIPv4('10.0.6.37'))
--   SELECT * FROM network.address_identity WHERE ip = toIPv4('10.0.6.37')
--
-- Declared facts come from the repo (scripts/address-inventory.py, published
-- by `task publish:address-inventory` into network.address_declared). Observed
-- facts already live in ClickHouse and are read where they are, so nothing new
-- collects anything:
--
--   network.mac_ip_history    DHCP leases and the router neighbor table, via
--                             the VyOS exporter (all time, per mac/ip/source)
--   network.observations      LLDP neighbors from the rack switch
--   otel.otel_metrics_gauge   kube-state-metrics: pod IPs, node pod CIDRs,
--                             service cluster IPs and load balancer IPs
--   network.oui_vendor        MAC vendor prefixes (task publish:oui)
--
-- Precedence for the name and the kind of one address (highest wins; ties go
-- to the most recently seen):
--   100  declared in the repo (VM, LXC, node, router interface, DHCP static)
--    80  Kubernetes (pod, service, load balancer, node pod network)
--    70  the MAC matches exactly one declared host (second address of a host,
--        for example the DHCP address a NixOS guest takes beside its static one)
--    60  DHCP client hostname (20 for a DHCP client with no hostname)
--    55  LLDP system name
--    10  seen on the wire only (neighbor table): no name, vendor from the MAC
-- The `source` column names the winner, `sources` lists every contributor.
--
-- /24 subnet rows (and the pod network rows) stay in the dictionary as the
-- IP_TRIE fallback: an address nothing knows still returns its zone and VLAN
-- and an empty name.

CREATE DATABASE IF NOT EXISTS network;

CREATE TABLE IF NOT EXISTS network.address_declared (
    published_at DateTime64(3),
    git_sha String,
    prefix String COMMENT 'CIDR: a.b.c.d/32 for a host, wider for a subnet',
    name String,
    kind LowCardinality(String) COMMENT 'vm, lxc, k8s_node, proxmox_host, router_interface, gateway, dhcp_static, virtual_ip, subnet, pod_network, service_network, alias',
    zone LowCardinality(String) COMMENT 'Router firewall zone',
    vlan UInt16,
    segment LowCardinality(String),
    mac String,
    node String COMMENT 'Proxmox node a guest is declared on',
    vmid UInt32,
    aliases Array(String),
    source String COMMENT 'repo file(s) the row was derived from',
    ref String
) ENGINE = MergeTree
ORDER BY (published_at, prefix)
-- The current snapshot is the newest published_at; the TTL only has to
-- outlive a long gap between publishes.
TTL toDateTime(published_at) + INTERVAL 400 DAY;

CREATE OR REPLACE VIEW network.address_declared_current AS
SELECT * EXCEPT (published_at), published_at
FROM network.address_declared
WHERE published_at = (SELECT max(published_at) FROM network.address_declared);

CREATE TABLE IF NOT EXISTS network.oui_vendor (
    oui String COMMENT 'First three octets, 6 lowercase hex digits',
    vendor String,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY oui;

CREATE OR REPLACE VIEW network.address_identity AS
WITH
    (
        SELECT arrayReverseSort(s -> toUInt8OrZero(splitByChar('/', s.1)[2]),
                                groupArray((prefix, zone, vlan, segment)))
        FROM network.address_declared_current
        WHERE kind = 'subnet'
    ) AS subnets,
    hist AS (
        SELECT ip, mac, source_type,
               min(first_seen) AS first_seen, max(last_seen) AS last_seen,
               anyLast(hostname) AS hostname
        FROM network.mac_ip_history
        WHERE toIPv4OrNull(ip) IS NOT NULL
        GROUP BY ip, mac, source_type
    ),
    mac_owner AS (
        SELECT mac, any(declared_name) AS name
        FROM (
            SELECT h.mac AS mac, d.name AS declared_name
            FROM (SELECT DISTINCT mac, ip FROM hist) AS h
            INNER JOIN (
                SELECT replaceOne(prefix, '/32', '') AS ip, name
                FROM network.address_declared_current
                WHERE endsWith(prefix, '/32') AND name != ''
                  AND kind IN ('vm', 'lxc', 'k8s_node', 'proxmox_host')
            ) AS d ON d.ip = h.ip
        )
        GROUP BY mac
        HAVING uniqExact(declared_name) = 1
    ),
    cand AS (
        -- declared in the repo
        SELECT prefix, name, kind, zone, vlan, segment, mac, aliases,
               source, ref, 100 AS rank, 0 AS observed,
               toDateTime(0) AS first_seen, toDateTime(0) AS last_seen
        FROM network.address_declared_current

        UNION ALL
        -- DHCP leases and the router neighbor table
        SELECT concat(h.ip, '/32') AS prefix,
               multiIf(h.owner != '', h.owner,
                       h.source_type = 'vyos_dhcp' AND ifNull(h.hostname, '') NOT IN ('', '-'), ifNull(h.hostname, ''),
                       '') AS name,
               if(h.source_type = 'vyos_dhcp', 'dhcp_client', 'host') AS kind,
               '' AS zone, toUInt16(0) AS vlan, '' AS segment, h.mac AS mac,
               CAST([], 'Array(String)') AS aliases,
               concat('network.mac_ip_history:', h.source_type,
                      if(h.owner != '', ' + mac match', '')) AS source,
               '' AS ref,
               multiIf(h.owner != '', 70,
                       h.source_type = 'vyos_dhcp' AND ifNull(h.hostname, '') NOT IN ('', '-'), 60,
                       h.source_type = 'vyos_dhcp', 20,
                       10) AS rank,
               1 AS observed, toDateTime(h.first_seen) AS first_seen, toDateTime(h.last_seen) AS last_seen
        FROM (
            -- a declared address keeps its declared name: the MAC match only
            -- names addresses the repo does not declare
            SELECT hist.*, if(hist.ip IN (
                       SELECT replaceOne(prefix, '/32', '')
                       FROM network.address_declared_current WHERE endsWith(prefix, '/32')),
                   '', ifNull(o.name, '')) AS owner
            FROM hist
            LEFT JOIN mac_owner AS o ON o.mac = hist.mac
        ) AS h

        UNION ALL
        -- LLDP neighbors (switches, access points)
        SELECT concat(ip_address, '/32'), anyLast(ifNull(hostname, '')), 'lldp_device',
               '', toUInt16(0), '', '', CAST([], 'Array(String)'),
               'network.observations:qss_lldp', '', 55, 1,
               toDateTime(min(timestamp)), toDateTime(max(timestamp))
        FROM network.observations
        WHERE source_type = 'qss_lldp' AND ifNull(ip_address, '') != ''
          AND toIPv4OrNull(ip_address) IS NOT NULL
        GROUP BY ip_address

        UNION ALL
        -- Kubernetes pods (host-network pods share their node's address)
        SELECT concat(Attributes['pod_ip'], '/32'),
               argMax(concat(Attributes['namespace'], '/', Attributes['pod']), TimeUnix),
               'pod', 'PODS', toUInt16(0), 'Kubernetes pods', '', CAST([], 'Array(String)'),
               'kube-state-metrics:kube_pod_info',
               argMax(Attributes['node'], TimeUnix), 80, 1,
               toDateTime(min(TimeUnix)), toDateTime(max(TimeUnix))
        FROM otel.otel_metrics_gauge
        WHERE MetricName = 'kube_pod_info' AND TimeUnix > now() - INTERVAL 1 HOUR
          AND Attributes['host_network'] = 'false'
          AND toIPv4OrNull(Attributes['pod_ip']) IS NOT NULL
        GROUP BY Attributes['pod_ip']

        UNION ALL
        -- Per-node pod networks: an unknown pod address still names its node
        SELECT Attributes['pod_cidr'], '', 'pod_network', 'PODS', toUInt16(0),
               concat('pods on ', argMax(Attributes['node'], TimeUnix)), '', CAST([], 'Array(String)'),
               'kube-state-metrics:kube_node_info', argMax(Attributes['node'], TimeUnix), 80, 1,
               toDateTime(min(TimeUnix)), toDateTime(max(TimeUnix))
        FROM otel.otel_metrics_gauge
        WHERE MetricName = 'kube_node_info' AND TimeUnix > now() - INTERVAL 1 HOUR
          AND Attributes['pod_cidr'] LIKE '%/%'
        GROUP BY Attributes['pod_cidr']

        UNION ALL
        -- Kubernetes service cluster IPs
        SELECT concat(Attributes['cluster_ip'], '/32'),
               argMax(concat(Attributes['namespace'], '/', Attributes['service']), TimeUnix),
               'service', 'PODS', toUInt16(0), 'Kubernetes services', '', CAST([], 'Array(String)'),
               'kube-state-metrics:kube_service_info', '', 80, 1,
               toDateTime(min(TimeUnix)), toDateTime(max(TimeUnix))
        FROM otel.otel_metrics_gauge
        WHERE MetricName = 'kube_service_info' AND TimeUnix > now() - INTERVAL 1 HOUR
          AND toIPv4OrNull(Attributes['cluster_ip']) IS NOT NULL
        GROUP BY Attributes['cluster_ip']

        UNION ALL
        -- Load balancer addresses (Cilium L2 announcements on the Services VLAN)
        SELECT concat(Attributes['ip'], '/32'),
               argMax(concat(Attributes['namespace'], '/', Attributes['service']), TimeUnix),
               'load_balancer', '', toUInt16(0), '', '',
               [argMax(concat(Attributes['namespace'], '/', Attributes['service']), TimeUnix)],
               'kube-state-metrics:kube_service_status_load_balancer_ingress', '', 80, 1,
               toDateTime(min(TimeUnix)), toDateTime(max(TimeUnix))
        FROM otel.otel_metrics_gauge
        WHERE MetricName = 'kube_service_status_load_balancer_ingress'
          AND TimeUnix > now() - INTERVAL 1 HOUR
          AND toIPv4OrNull(Attributes['ip']) IS NOT NULL
        GROUP BY Attributes['ip']
    ),
    merged AS (
        SELECT
            prefix,
            argMaxIf(name, (rank, last_seen), name != '') AS w_name,
            argMax(kind, (rank, last_seen)) AS w_kind,
            argMaxIf(zone, rank, zone != '') AS w_zone,
            argMaxIf(vlan, rank, zone != '') AS w_vlan,
            argMaxIf(segment, rank, segment != '') AS w_segment,
            if(countIf(observed = 1 AND mac != '') > 0,
               argMaxIf(mac, last_seen, observed = 1 AND mac != ''),
               argMaxIf(mac, rank, mac != '')) AS w_mac,
            argMax(source, (rank, last_seen)) AS w_source,
            arraySort(groupUniqArray(source)) AS w_sources,
            arrayDistinct(arrayFlatten(groupArray(aliases))) AS w_aliases,
            max(is_declared) AS w_declared,
            max(observed) AS w_observed,
            minIf(first_seen, observed = 1) AS w_first_seen,
            maxIf(last_seen, observed = 1) AS w_last_seen,
            argMaxIf(ref, rank, ref != '') AS w_ref
        FROM (SELECT *, toUInt8(rank = 100) AS is_declared FROM cand)
        GROUP BY prefix
    )
SELECT
    prefix, ip, name, kind, zone, vlan, segment, mac, vendor, source, sources, aliases,
    declared, observed, first_seen, last_seen, ref,
    multiIf(
        name != '', name,
        kind = 'subnet', concat('unnamed address in ', if(segment != '', segment, prefix)),
        kind IN ('pod_network', 'service_network'), if(segment != '', segment, kind),
        mac != '' AND vendor != '', concat('unnamed ', vendor, ' device ', mac),
        mac != '', concat('unnamed device ', mac),
        'unknown') AS label
FROM (
    SELECT
        m.prefix AS prefix,
        if(endsWith(m.prefix, '/32'), toIPv4OrNull(replaceOne(m.prefix, '/32', '')), NULL) AS ip,
        m.w_name AS name,
        m.w_kind AS kind,
        -- the router's subnet table is authoritative for a host's zone and VLAN
        if(subnet.2 != '', subnet.2, m.w_zone) AS zone,
        if(subnet.3 != 0, subnet.3, m.w_vlan) AS vlan,
        if(subnet.4 != '', subnet.4, m.w_segment) AS segment,
        m.w_mac AS mac,
        multiIf(m.w_mac = '', '',
                ov.vendor != '', ov.vendor,
                bitAnd(reinterpretAsUInt8(unhex(substring(replaceAll(m.w_mac, ':', ''), 1, 2))), 2) != 0,
                'locally administered (virtual or randomized)',
                '') AS vendor,
        m.w_source AS source,
        m.w_sources AS sources,
        arrayFilter(a -> a != m.w_name, m.w_aliases) AS aliases,
        m.w_declared AS declared,
        m.w_observed AS observed,
        m.w_first_seen AS first_seen,
        m.w_last_seen AS last_seen,
        m.w_ref AS ref,
        if(endsWith(m.prefix, '/32'),
           arrayFirst(s -> isIPAddressInRange(replaceOne(m.prefix, '/32', ''), s.1), subnets),
           CAST(('', '', 0, ''), 'Tuple(String, String, UInt16, String)')) AS subnet
    FROM merged AS m
    LEFT JOIN (
        SELECT oui, argMax(vendor, loaded_at) AS vendor
        FROM network.oui_vendor
        GROUP BY oui
    ) AS ov ON ov.oui = lower(substring(replaceAll(m.w_mac, ':', ''), 1, 6))
);

-- The dictionary loads over a local connection as a dedicated reader. A
-- CLICKHOUSE dictionary source authenticates as `default` unless told
-- otherwise, and this server has no `default` user. The reader has no password
-- and is only accepted from inside the container (HOST LOCAL); Caddy and the
-- other hosts reach ClickHouse from 10.0.2.2 and cannot use it. It is read-only
-- and sees only what the identity view reads.
CREATE ROLE IF NOT EXISTS address_dictionary_role;
GRANT SELECT ON network.* TO address_dictionary_role;
GRANT SELECT ON otel.otel_metrics_gauge TO address_dictionary_role;
CREATE USER IF NOT EXISTS address_dictionary IDENTIFIED WITH no_password HOST LOCAL
    SETTINGS readonly = 1;
GRANT address_dictionary_role TO address_dictionary;
ALTER USER address_dictionary DEFAULT ROLE address_dictionary_role;
-- otel tables carry a row policy; a user no policy names sees no rows.
CREATE ROW POLICY OR REPLACE address_dictionary_rows ON otel.otel_metrics_gauge
    FOR SELECT USING 1 TO address_dictionary;

-- dictGet('network.identity', 'name', ip) for any query, dashboard or alert
-- rule. IP_TRIE keys are CIDR prefixes: a /32 host row beats the /24 subnet
-- row beneath it, which is what an address nothing knows falls back to.
CREATE OR REPLACE DICTIONARY network.identity (
    prefix String,
    name String DEFAULT '',
    label String DEFAULT 'unknown',
    kind String DEFAULT 'unknown',
    zone String DEFAULT '',
    vlan UInt16 DEFAULT 0,
    segment String DEFAULT '',
    mac String DEFAULT '',
    vendor String DEFAULT '',
    source String DEFAULT '',
    declared UInt8 DEFAULT 0,
    observed UInt8 DEFAULT 0,
    last_seen DateTime DEFAULT '1970-01-02 00:00:00'
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'address_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, name, label, kind, zone, vlan, segment, mac, vendor, source, declared, observed, last_seen FROM network.address_identity'))
LIFETIME(MIN 120 MAX 300)
LAYOUT(IP_TRIE());
