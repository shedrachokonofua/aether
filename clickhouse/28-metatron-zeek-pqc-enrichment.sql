-- Metatron Track C: Zeek 10-package typed tables, passive non-PQC wire
-- telemetry, 10 free enrichment dictionaries, and Tailscale PQ peer history.
--
-- Idempotent: safe to run both on empty ClickHouse volumes via
-- /docker-entrypoint-initdb.d and repeatedly via clickhouse-client --multiquery.
--
-- Dictionary reader contract:
-- ClickHouse CLICKHOUSE() dictionary sources default to user `default`, which
-- does not exist on this server. Every dictionary below loads over a local
-- loopback connection using the passwordless, HOST LOCAL, read-only user
-- `metatron_dictionary` (same pattern as network.identity / address_dictionary).

CREATE DATABASE IF NOT EXISTS zeek;
CREATE DATABASE IF NOT EXISTS suricata;
CREATE DATABASE IF NOT EXISTS metatron;

-- =============================================================================
-- 1. Dedicated local dictionary reader (HOST LOCAL, readonly, zero `default`)
-- =============================================================================
CREATE ROLE IF NOT EXISTS metatron_dictionary_role;
GRANT SELECT ON metatron.* TO metatron_dictionary_role;

CREATE USER IF NOT EXISTS metatron_dictionary
    IDENTIFIED WITH no_password
    HOST LOCAL
    SETTINGS readonly = 1;

GRANT metatron_dictionary_role TO metatron_dictionary;
ALTER USER metatron_dictionary DEFAULT ROLE metatron_dictionary_role;

-- =============================================================================
-- 2. Extend existing Zeek & Suricata typed tables + MVs (PQC + JA4 + Community ID)
-- =============================================================================
ALTER TABLE zeek.conn
    ADD COLUMN IF NOT EXISTS community_id String DEFAULT '';

ALTER TABLE zeek.ssl
    ADD COLUMN IF NOT EXISTS curve LowCardinality(String) DEFAULT '',
    ADD COLUMN IF NOT EXISTS ja4 String DEFAULT '',
    ADD COLUMN IF NOT EXISTS ja4s String DEFAULT '',
    ADD COLUMN IF NOT EXISTS community_id String DEFAULT '';

ALTER TABLE zeek.ssh
    ADD COLUMN IF NOT EXISTS kex_alg LowCardinality(String) DEFAULT '',
    ADD COLUMN IF NOT EXISTS cipher_alg LowCardinality(String) DEFAULT '',
    ADD COLUMN IF NOT EXISTS mac_alg LowCardinality(String) DEFAULT '',
    ADD COLUMN IF NOT EXISTS hassh String DEFAULT '',
    ADD COLUMN IF NOT EXISTS hassh_server String DEFAULT '',
    ADD COLUMN IF NOT EXISTS community_id String DEFAULT '';

ALTER TABLE suricata.alert
    ADD COLUMN IF NOT EXISTS community_id String DEFAULT '';

ALTER TABLE suricata.tls
    ADD COLUMN IF NOT EXISTS tls_ja4 String DEFAULT '',
    ADD COLUMN IF NOT EXISTS tls_ja4s String DEFAULT '',
    ADD COLUMN IF NOT EXISTS community_id String DEFAULT '';

-- Atomically update existing MVs so newly added columns populate immediately
-- from zeek.ingest and suricata.ingest without dropping in-flight rows.
-- zeek.conn_mv's query now lives in 30-zeek-sensor.sql (adds the sensor
-- column; keeps community_id). Change it there, not here.

ALTER TABLE zeek.ssl_mv MODIFY QUERY
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    LogAttributes['version'] AS version,
    LogAttributes['cipher'] AS cipher,
    LogAttributes['server_name'] AS server_name,
    LogAttributes['established'] = 'true' AS established,
    LogAttributes['ssl_history'] AS ssl_history,
    LogAttributes['subject'] AS subject,
    LogAttributes['issuer'] AS issuer,
    LogAttributes['validation_status'] AS validation_status,
    if(LogAttributes['curve'] != '', LogAttributes['curve'], LogAttributes['server_key_share_group']) AS curve,
    LogAttributes['ja4'] AS ja4,
    LogAttributes['ja4s'] AS ja4s,
    LogAttributes['community_id'] AS community_id
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%ssl.log';

ALTER TABLE zeek.ssh_mv MODIFY QUERY
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    toUInt8OrZero(LogAttributes['version']) AS version,
    toUInt16OrZero(LogAttributes['auth_attempts']) AS auth_attempts,
    LogAttributes['direction'] AS direction,
    LogAttributes['client'] AS client,
    LogAttributes['server'] AS server,
    LogAttributes['auth_success'] = 'true' AS auth_success,
    LogAttributes['kex_alg'] AS kex_alg,
    LogAttributes['cipher_alg'] AS cipher_alg,
    LogAttributes['mac_alg'] AS mac_alg,
    LogAttributes['hassh'] AS hassh,
    if(LogAttributes['hassh_server'] != '', LogAttributes['hassh_server'], LogAttributes['hasshServer']) AS hassh_server,
    LogAttributes['community_id'] AS community_id
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%ssh.log';

ALTER TABLE suricata.alert_mv MODIFY QUERY
SELECT
    Timestamp,
    toUInt64OrZero(LogAttributes['flow_id']) AS flow_id,
    toIPv4OrDefault(LogAttributes['src_ip']) AS src_ip,
    toUInt16OrZero(LogAttributes['src_port']) AS src_port,
    toIPv4OrDefault(LogAttributes['dest_ip']) AS dest_ip,
    toUInt16OrZero(LogAttributes['dest_port']) AS dest_port,
    LogAttributes['proto'] AS proto,
    LogAttributes['app_proto'] AS app_proto,
    JSONExtractString(LogAttributes['alert'], 'action') AS alert_action,
    JSONExtractUInt(LogAttributes['alert'], 'gid') AS alert_gid,
    JSONExtractUInt(LogAttributes['alert'], 'signature_id') AS alert_signature_id,
    JSONExtractUInt(LogAttributes['alert'], 'rev') AS alert_rev,
    JSONExtractString(LogAttributes['alert'], 'signature') AS alert_signature,
    JSONExtractString(LogAttributes['alert'], 'category') AS alert_category,
    toUInt8(JSONExtractUInt(LogAttributes['alert'], 'severity')) AS alert_severity,
    LogAttributes['in_iface'] AS in_iface,
    JSONExtract(LogAttributes['vlan'], 'Array(UInt16)') AS vlan,
    LogAttributes['community_id'] AS community_id
FROM suricata.ingest
WHERE LogAttributes['event_type'] = 'alert';

ALTER TABLE suricata.tls_mv MODIFY QUERY
SELECT
    Timestamp,
    toUInt64OrZero(LogAttributes['flow_id']) AS flow_id,
    toIPv4OrDefault(LogAttributes['src_ip']) AS src_ip,
    toUInt16OrZero(LogAttributes['src_port']) AS src_port,
    toIPv4OrDefault(LogAttributes['dest_ip']) AS dest_ip,
    toUInt16OrZero(LogAttributes['dest_port']) AS dest_port,
    LogAttributes['proto'] AS proto,
    JSONExtractString(LogAttributes['tls'], 'sni') AS tls_sni,
    JSONExtractString(LogAttributes['tls'], 'version') AS tls_version,
    JSONExtractString(LogAttributes['tls'], 'subject') AS tls_subject,
    JSONExtractString(LogAttributes['tls'], 'issuerdn') AS tls_issuerdn,
    JSONExtractString(LogAttributes['tls'], 'fingerprint') AS tls_fingerprint,
    JSONExtractString(LogAttributes['tls'], 'ja3', 'hash') AS tls_ja3_hash,
    JSONExtractString(LogAttributes['tls'], 'ja3s', 'hash') AS tls_ja3s_hash,
    LogAttributes['in_iface'] AS in_iface,
    JSONExtractString(LogAttributes['tls'], 'ja4') AS tls_ja4,
    JSONExtractString(LogAttributes['tls'], 'ja4s') AS tls_ja4s,
    LogAttributes['community_id'] AS community_id
FROM suricata.ingest
WHERE LogAttributes['event_type'] = 'tls';

-- =============================================================================
-- 3. New Zeek typed tables (all 90-day TTL) + MVs from zeek.ingest
-- =============================================================================

-- X.509 certificate telemetry (passive classical RSA/ECDSA cert detection)
CREATE TABLE IF NOT EXISTS zeek.x509 (
    Timestamp DateTime64(9),
    fingerprint String,
    certificate_version UInt8,
    certificate_serial String,
    certificate_subject String,
    certificate_issuer String,
    certificate_not_valid_before DateTime64(3),
    certificate_not_valid_after DateTime64(3),
    certificate_key_alg LowCardinality(String),
    certificate_sig_alg LowCardinality(String),
    certificate_key_type LowCardinality(String),
    certificate_key_length UInt16,
    certificate_curve LowCardinality(String),
    san_dns Array(String),
    basic_constraints_ca Bool,
    host_cert Bool,
    client_cert Bool
) ENGINE = MergeTree()
ORDER BY (Timestamp, fingerprint)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.x509_mv TO zeek.x509 AS
SELECT
    Timestamp,
    LogAttributes['fingerprint'] AS fingerprint,
    toUInt8OrZero(LogAttributes['certificate.version']) AS certificate_version,
    LogAttributes['certificate.serial'] AS certificate_serial,
    LogAttributes['certificate.subject'] AS certificate_subject,
    LogAttributes['certificate.issuer'] AS certificate_issuer,
    fromUnixTimestamp64Milli(toInt64(toFloat64OrZero(LogAttributes['certificate.not_valid_before']) * 1000)) AS certificate_not_valid_before,
    fromUnixTimestamp64Milli(toInt64(toFloat64OrZero(LogAttributes['certificate.not_valid_after']) * 1000)) AS certificate_not_valid_after,
    LogAttributes['certificate.key_alg'] AS certificate_key_alg,
    LogAttributes['certificate.sig_alg'] AS certificate_sig_alg,
    LogAttributes['certificate.key_type'] AS certificate_key_type,
    toUInt16OrZero(LogAttributes['certificate.key_length']) AS certificate_key_length,
    LogAttributes['certificate.curve'] AS certificate_curve,
    JSONExtract(if(LogAttributes['san.dns'] != '', LogAttributes['san.dns'], '[]'), 'Array(String)') AS san_dns,
    LogAttributes['basic_constraints.ca'] = 'true' AS basic_constraints_ca,
    LogAttributes['host_cert'] = 'true' AS host_cert,
    LogAttributes['client_cert'] = 'true' AS client_cert
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%x509.log';

-- DHCP & JA4D IoT OS/firmware fingerprinting
CREATE TABLE IF NOT EXISTS zeek.dhcp (
    Timestamp DateTime64(9),
    uids Array(String),
    client_addr IPv4,
    server_addr IPv4,
    mac String,
    host_name String,
    client_fqdn String,
    domain String,
    requested_addr IPv4,
    assigned_addr IPv4,
    lease_time Float64,
    msg_types Array(String),
    ja4d String,
    source_log LowCardinality(String)
) ENGINE = MergeTree()
ORDER BY (Timestamp, mac, client_addr)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.dhcp_mv TO zeek.dhcp AS
SELECT
    Timestamp,
    JSONExtract(if(LogAttributes['uids'] != '', LogAttributes['uids'], '[]'), 'Array(String)') AS uids,
    toIPv4OrDefault(LogAttributes['client_addr']) AS client_addr,
    toIPv4OrDefault(LogAttributes['server_addr']) AS server_addr,
    lower(LogAttributes['mac']) AS mac,
    LogAttributes['host_name'] AS host_name,
    LogAttributes['client_fqdn'] AS client_fqdn,
    LogAttributes['domain'] AS domain,
    toIPv4OrDefault(LogAttributes['requested_addr']) AS requested_addr,
    toIPv4OrDefault(LogAttributes['assigned_addr']) AS assigned_addr,
    toFloat64OrZero(LogAttributes['lease_time']) AS lease_time,
    JSONExtract(if(LogAttributes['msg_types'] != '', LogAttributes['msg_types'], '[]'), 'Array(String)') AS msg_types,
    LogAttributes['ja4d'] AS ja4d,
    'dhcp.log' AS source_log
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%dhcp.log';

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.ja4d_mv TO zeek.dhcp AS
SELECT
    Timestamp,
    if(LogAttributes['uid'] != '', [LogAttributes['uid']], CAST([], 'Array(String)')) AS uids,
    toIPv4OrDefault(if(LogAttributes['client_addr'] != '', LogAttributes['client_addr'], LogAttributes['id.orig_h'])) AS client_addr,
    toIPv4OrDefault(if(LogAttributes['server_addr'] != '', LogAttributes['server_addr'], LogAttributes['id.resp_h'])) AS server_addr,
    lower(if(LogAttributes['mac'] != '', LogAttributes['mac'], LogAttributes['client_mac'])) AS mac,
    LogAttributes['host_name'] AS host_name,
    '' AS client_fqdn,
    '' AS domain,
    toIPv4OrDefault(LogAttributes['requested_addr']) AS requested_addr,
    toIPv4OrDefault(LogAttributes['assigned_addr']) AS assigned_addr,
    toFloat64(0) AS lease_time,
    CAST([], 'Array(String)') AS msg_types,
    if(LogAttributes['ja4d'] != '', LogAttributes['ja4d'], LogAttributes['fingerprint']) AS ja4d,
    'ja4d.log' AS source_log
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%ja4d.log';

-- L2 ARP spoofing & gratuitous flood telemetry (zeek-package-ARP)
CREATE TABLE IF NOT EXISTS zeek.arp (
    Timestamp DateTime64(9),
    operation LowCardinality(String),
    src_mac String,
    dst_mac String,
    orig_h IPv4,
    orig_hw String,
    resp_h IPv4,
    resp_hw String
) ENGINE = MergeTree()
ORDER BY (Timestamp, orig_h, src_mac)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.arp_mv TO zeek.arp AS
SELECT
    Timestamp,
    LogAttributes['operation'] AS operation,
    lower(LogAttributes['src_mac']) AS src_mac,
    lower(LogAttributes['dst_mac']) AS dst_mac,
    toIPv4OrDefault(LogAttributes['orig_h']) AS orig_h,
    lower(LogAttributes['orig_hw']) AS orig_hw,
    toIPv4OrDefault(LogAttributes['resp_h']) AS resp_h,
    lower(LogAttributes['resp_hw']) AS resp_hw
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%arp.log';

-- Long-lived open connections (zeek-long-connections: C2 / reverse-shell beacons)
CREATE TABLE IF NOT EXISTS zeek.conn_long (
    Timestamp DateTime64(9),
    uid String,
    id_orig_h IPv4,
    id_orig_p UInt16,
    id_resp_h IPv4,
    id_resp_p UInt16,
    proto LowCardinality(String),
    service LowCardinality(String),
    duration Float64,
    orig_bytes UInt64,
    resp_bytes UInt64,
    conn_state LowCardinality(String),
    community_id String
) ENGINE = MergeTree()
ORDER BY (Timestamp, id_orig_h, id_resp_h)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.conn_long_mv TO zeek.conn_long AS
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    LogAttributes['proto'] AS proto,
    LogAttributes['service'] AS service,
    toFloat64OrZero(LogAttributes['duration']) AS duration,
    toUInt64OrZero(LogAttributes['orig_bytes']) AS orig_bytes,
    toUInt64OrZero(LogAttributes['resp_bytes']) AS resp_bytes,
    LogAttributes['conn_state'] AS conn_state,
    LogAttributes['community_id'] AS community_id
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%conn_long.log';

-- mDNS & SSDP local IoT discovery telemetry
CREATE TABLE IF NOT EXISTS zeek.mdns (
    Timestamp DateTime64(9),
    uid String,
    id_orig_h IPv4,
    id_resp_h IPv4,
    query String,
    qtype_name LowCardinality(String),
    answers String
) ENGINE = MergeTree()
ORDER BY (Timestamp, id_orig_h, query)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.mdns_mv TO zeek.mdns AS
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    LogAttributes['query'] AS query,
    LogAttributes['qtype_name'] AS qtype_name,
    LogAttributes['answers'] AS answers
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%mdns.log';

CREATE TABLE IF NOT EXISTS zeek.ssdp (
    Timestamp DateTime64(9),
    uid String,
    id_orig_h IPv4,
    id_resp_h IPv4,
    method LowCardinality(String),
    uri String,
    server String,
    location String,
    st String,
    usn String
) ENGINE = MergeTree()
ORDER BY (Timestamp, id_orig_h)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.ssdp_mv TO zeek.ssdp AS
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    LogAttributes['method'] AS method,
    LogAttributes['uri'] AS uri,
    LogAttributes['server'] AS server,
    LogAttributes['location'] AS location,
    LogAttributes['st'] AS st,
    LogAttributes['usn'] AS usn
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%ssdp.log';

-- Rogue / observed VPN tunnel telemetry (Spicy WireGuard, OpenVPN, IPsec)
CREATE TABLE IF NOT EXISTS zeek.vpn_tunnel (
    Timestamp DateTime64(9),
    uid String,
    vpn_proto LowCardinality(String),
    id_orig_h IPv4,
    id_orig_p UInt16,
    id_resp_h IPv4,
    id_resp_p UInt16,
    detail String
) ENGINE = MergeTree()
ORDER BY (Timestamp, vpn_proto, id_orig_h)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.vpn_tunnel_mv TO zeek.vpn_tunnel AS
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    multiIf(
        LogAttributes['log.file.name'] LIKE '%wireguard.log', 'wireguard',
        LogAttributes['log.file.name'] LIKE '%openvpn.log', 'openvpn',
        'ipsec'
    ) AS vpn_proto,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    Body AS detail
FROM zeek.ingest
WHERE LogAttributes['log.file.name'] LIKE '%wireguard.log'
   OR LogAttributes['log.file.name'] LIKE '%openvpn.log'
   OR LogAttributes['log.file.name'] LIKE '%ipsec.log';

-- =============================================================================
-- 4. Ten Free ClickHouse Enrichment Tables & Dictionaries
-- Populated by scripts/metatron-refresh-dicts.py (metatron-refresh-dicts.timer)
-- =============================================================================

-- 1) IPinfo Lite (Country + ASN CIDR trie)
CREATE TABLE IF NOT EXISTS metatron.dict_ipinfo_asn (
    prefix String,
    country_code LowCardinality(String),
    country_name String,
    continent_code LowCardinality(String),
    asn String,
    as_name String,
    as_domain String,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY prefix;

CREATE OR REPLACE DICTIONARY metatron.ipinfo_asn_dict (
    prefix String,
    country_code String DEFAULT '',
    country_name String DEFAULT '',
    continent_code String DEFAULT '',
    asn String DEFAULT '',
    as_name String DEFAULT '',
    as_domain String DEFAULT ''
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, argMax(country_code, loaded_at) AS country_code, argMax(country_name, loaded_at) AS country_name, argMax(continent_code, loaded_at) AS continent_code, argMax(asn, loaded_at) AS asn, argMax(as_name, loaded_at) AS as_name, argMax(as_domain, loaded_at) AS as_domain FROM metatron.dict_ipinfo_asn GROUP BY prefix'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(IP_TRIE());

-- 2) JA4DB (FoxIO known benign vs malware TLS/app fingerprints)
CREATE TABLE IF NOT EXISTS metatron.dict_ja4db (
    ja4 String,
    application String,
    library String,
    device String,
    os String,
    category LowCardinality(String),
    verified UInt8,
    notes String,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY ja4;

CREATE OR REPLACE DICTIONARY metatron.ja4db_dict (
    ja4 String,
    application String DEFAULT '',
    library String DEFAULT '',
    device String DEFAULT '',
    os String DEFAULT '',
    category String DEFAULT 'unknown',
    verified UInt8 DEFAULT 0,
    notes String DEFAULT ''
)
PRIMARY KEY ja4
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT ja4, argMax(application, loaded_at) AS application, argMax(library, loaded_at) AS library, argMax(device, loaded_at) AS device, argMax(os, loaded_at) AS os, argMax(category, loaded_at) AS category, argMax(verified, loaded_at) AS verified, argMax(notes, loaded_at) AS notes FROM metatron.dict_ja4db GROUP BY ja4'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(COMPLEX_KEY_HASHED());

-- 3) IEEE OUI (MAC vendor lookup; 6 lowercase hex digits)
CREATE TABLE IF NOT EXISTS metatron.dict_ieee_oui (
    oui String,
    vendor String,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY oui;

CREATE OR REPLACE DICTIONARY metatron.ieee_oui_dict (
    oui String,
    vendor String DEFAULT ''
)
PRIMARY KEY oui
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT oui, argMax(vendor, loaded_at) AS vendor FROM metatron.dict_ieee_oui GROUP BY oui'))
LIFETIME(MIN 600 MAX 1200)
LAYOUT(COMPLEX_KEY_HASHED());

-- 4) DoH bypass providers (dibdot + HaGeZi domains & IPv4s)
CREATE TABLE IF NOT EXISTS metatron.dict_doh_providers (
    indicator String,
    indicator_type LowCardinality(String),
    source LowCardinality(String),
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY indicator;

CREATE OR REPLACE DICTIONARY metatron.doh_providers_dict (
    indicator String,
    indicator_type String DEFAULT '',
    source String DEFAULT ''
)
PRIMARY KEY indicator
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT indicator, argMax(indicator_type, loaded_at) AS indicator_type, argMax(source, loaded_at) AS source FROM metatron.dict_doh_providers GROUP BY indicator'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(COMPLEX_KEY_HASHED());

-- 5) abuse.ch (ThreatFox + URLhaus + Feodo IPs, domains, JA4/hashes)
CREATE TABLE IF NOT EXISTS metatron.dict_abusech_ioc (
    indicator String,
    indicator_type LowCardinality(String),
    feed LowCardinality(String),
    malware_family String,
    threat_type LowCardinality(String),
    confidence UInt8,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY indicator;

CREATE OR REPLACE DICTIONARY metatron.abusech_ioc_dict (
    indicator String,
    indicator_type String DEFAULT '',
    feed String DEFAULT '',
    malware_family String DEFAULT '',
    threat_type String DEFAULT '',
    confidence UInt8 DEFAULT 0
)
PRIMARY KEY indicator
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT indicator, argMax(indicator_type, loaded_at) AS indicator_type, argMax(feed, loaded_at) AS feed, argMax(malware_family, loaded_at) AS malware_family, argMax(threat_type, loaded_at) AS threat_type, argMax(confidence, loaded_at) AS confidence FROM metatron.dict_abusech_ioc GROUP BY indicator'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(COMPLEX_KEY_HASHED());

-- 6) Tor Exit Nodes
CREATE TABLE IF NOT EXISTS metatron.dict_tor_exits (
    ip String,
    is_tor_exit UInt8,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY ip;

CREATE OR REPLACE DICTIONARY metatron.tor_exits_dict (
    ip String,
    is_tor_exit UInt8 DEFAULT 0
)
PRIMARY KEY ip
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT ip, argMax(is_tor_exit, loaded_at) AS is_tor_exit FROM metatron.dict_tor_exits GROUP BY ip'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(COMPLEX_KEY_HASHED());

-- 7) Spamhaus DROP / EDROP CIDRs
CREATE TABLE IF NOT EXISTS metatron.dict_spamhaus_drop (
    prefix String,
    sbl_ref String,
    list_name LowCardinality(String),
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY prefix;

CREATE OR REPLACE DICTIONARY metatron.spamhaus_drop_dict (
    prefix String,
    sbl_ref String DEFAULT '',
    list_name String DEFAULT ''
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, argMax(sbl_ref, loaded_at) AS sbl_ref, argMax(list_name, loaded_at) AS list_name FROM metatron.dict_spamhaus_drop GROUP BY prefix'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(IP_TRIE());

-- 8) FireHOL Levels 1-3 CIDRs
CREATE TABLE IF NOT EXISTS metatron.dict_firehol (
    prefix String,
    level UInt8,
    list_name LowCardinality(String),
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY prefix;

CREATE OR REPLACE DICTIONARY metatron.firehol_dict (
    prefix String,
    level UInt8 DEFAULT 0,
    list_name String DEFAULT ''
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, argMax(level, loaded_at) AS level, argMax(list_name, loaded_at) AS list_name FROM metatron.dict_firehol GROUP BY prefix'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(IP_TRIE());

-- 9) Tranco Top 1M (false-positive suppressor)
CREATE TABLE IF NOT EXISTS metatron.dict_tranco_top1m (
    domain String,
    rank UInt32,
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY domain;

CREATE OR REPLACE DICTIONARY metatron.tranco_top1m_dict (
    domain String,
    rank UInt32 DEFAULT 0
)
PRIMARY KEY domain
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT domain, argMax(rank, loaded_at) AS rank FROM metatron.dict_tranco_top1m GROUP BY domain'))
LIFETIME(MIN 600 MAX 1200)
LAYOUT(COMPLEX_KEY_HASHED());

-- 10) Cloud IP ranges (AWS, GCP, Cloudflare, OCI, Hetzner, DigitalOcean)
CREATE TABLE IF NOT EXISTS metatron.dict_cloud_ip_ranges (
    prefix String,
    provider LowCardinality(String),
    region LowCardinality(String),
    service LowCardinality(String),
    loaded_at DateTime
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY prefix;

CREATE OR REPLACE DICTIONARY metatron.cloud_ip_ranges_dict (
    prefix String,
    provider String DEFAULT '',
    region String DEFAULT '',
    service String DEFAULT ''
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, argMax(provider, loaded_at) AS provider, argMax(region, loaded_at) AS region, argMax(service, loaded_at) AS service FROM metatron.dict_cloud_ip_ranges GROUP BY prefix'))
LIFETIME(MIN 600 MAX 1200)
LAYOUT(IP_TRIE());

-- =============================================================================
-- 5. Tailscale Peer Classical-Fallback Alert View
-- Base table metatron.tailscale_devices_history, metatron.v_tailscale_devices_current,
-- and metatron.tailscale_devices_dict are defined authoritatively in 27-metatron.sql.
-- =============================================================================

-- Active Tailscale peers falling back to classical WireGuard (< v1.106.3 or non-PQ handshake)
CREATE OR REPLACE VIEW metatron.v_tailscale_classical_fallback AS
SELECT
    tailscale_ip,
    hostname,
    user_login,
    os,
    client_version,
    tags_csv,
    is_external,
    hybrid_pq_capable,
    hybrid_pq_active,
    wireguard_protocol,
    last_seen,
    observed_at
FROM metatron.v_tailscale_devices_current
WHERE authorized = 1
  AND last_seen >= now() - INTERVAL 7 DAY
  AND (hybrid_pq_capable = 0 OR (wireguard_protocol != 'wg-v1-ts-pqh-v1' AND wireguard_protocol != 'unknown'));

-- =============================================================================
-- 6. Passive Non-PQC Wire Detection Views (Layer 1 of 4-Layer CBOM / CNSA 2.0)
-- =============================================================================

-- TLS handshakes negotiating classical KEX or TLS < 1.3 (HNDL Queue 1)
CREATE OR REPLACE VIEW metatron.v_pqc_wire_tls_classical AS
SELECT
    Timestamp,
    uid,
    community_id,
    id_orig_h,
    id_resp_h,
    id_resp_p,
    server_name,
    version,
    cipher,
    curve,
    ja4,
    ja4s,
    multiIf(
        positionCaseInsensitive(curve, 'MLKEM1024') > 0 OR curve IN ('0x0202', '0x11ee'), toUInt8(5),
        positionCaseInsensitive(curve, 'MLKEM768') > 0 OR positionCaseInsensitive(curve, 'Kyber768') > 0 OR curve IN ('0x0201', '0x11ec', '0x11ed', '0x6399'), toUInt8(3),
        toUInt8(0)
    ) AS nist_quantum_security_level,
    multiIf(
        version != 'TLSv13', concat('legacy_tls_version:', version),
        curve = '', 'tls13_curve_not_recorded',
        concat('classical_tls13_kex:', curve)
    ) AS non_pqc_reason
FROM zeek.ssl
WHERE established = true
  AND (
      version != 'TLSv13'
      OR (
          positionCaseInsensitive(curve, 'MLKEM') = 0
          AND positionCaseInsensitive(curve, 'Kyber') = 0
          AND curve NOT IN ('0x0200', '0x0201', '0x0202', '0x11ec', '0x11ed', '0x11ee', '0x6399')
      )
  );

-- SSH sessions negotiating classical KEX (catches overrides like Mac mini apple.conf ecdh-sha2-nistp256)
CREATE OR REPLACE VIEW metatron.v_pqc_wire_ssh_classical AS
SELECT
    Timestamp,
    uid,
    community_id,
    id_orig_h,
    id_resp_h,
    id_resp_p,
    direction,
    client,
    server,
    kex_alg,
    cipher_alg,
    mac_alg,
    hassh,
    hassh_server,
    auth_success,
    multiIf(
        positionCaseInsensitive(kex_alg, 'mlkem1024') > 0, toUInt8(5),
        positionCaseInsensitive(kex_alg, 'mlkem768') > 0 OR positionCaseInsensitive(kex_alg, 'sntrup761') > 0, toUInt8(3),
        toUInt8(0)
    ) AS nist_quantum_security_level,
    concat('classical_ssh_kex:', kex_alg) AS non_pqc_reason
FROM zeek.ssh
WHERE kex_alg != ''
  AND positionCaseInsensitive(kex_alg, 'mlkem') = 0
  AND positionCaseInsensitive(kex_alg, 'sntrup761') = 0;

-- X.509 certificates signed with classical RSA/ECDSA/Ed25519 (Queue 2: Auth & Signing)
CREATE OR REPLACE VIEW metatron.v_pqc_wire_x509_classical AS
SELECT
    Timestamp,
    fingerprint,
    certificate_subject,
    certificate_issuer,
    certificate_key_alg,
    certificate_key_type,
    certificate_key_length,
    certificate_sig_alg,
    certificate_not_valid_after,
    san_dns,
    basic_constraints_ca,
    multiIf(
        positionCaseInsensitive(certificate_sig_alg, 'ML-DSA-87') > 0 OR positionCaseInsensitive(certificate_sig_alg, 'SLH-DSA') > 0, toUInt8(5),
        positionCaseInsensitive(certificate_sig_alg, 'ML-DSA-65') > 0, toUInt8(3),
        toUInt8(0)
    ) AS nist_quantum_security_level,
    concat('classical_x509_sig:', certificate_sig_alg) AS non_pqc_reason
FROM zeek.x509
WHERE certificate_sig_alg != ''
  AND positionCaseInsensitive(certificate_sig_alg, 'ML-DSA') = 0
  AND positionCaseInsensitive(certificate_sig_alg, 'SLH-DSA') = 0
  AND positionCaseInsensitive(certificate_sig_alg, 'DILITHIUM') = 0;

-- Unified 24h passive non-PQC wire posture summary (splits HNDL KEX vs Auth/Signing queues)
CREATE OR REPLACE VIEW metatron.v_pqc_wire_summary AS
SELECT
    'transport_kex' AS crypto_role,
    'tls' AS protocol,
    toString(id_resp_h) AS target_ip,
    id_resp_p AS target_port,
    server_name AS target_label,
    non_pqc_reason AS weakness,
    count() AS observed_sessions_24h,
    max(Timestamp) AS last_seen
FROM metatron.v_pqc_wire_tls_classical
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY target_ip, target_port, target_label, weakness

UNION ALL

SELECT
    'transport_kex' AS crypto_role,
    'ssh' AS protocol,
    toString(id_resp_h) AS target_ip,
    id_resp_p AS target_port,
    server AS target_label,
    non_pqc_reason AS weakness,
    count() AS observed_sessions_24h,
    max(Timestamp) AS last_seen
FROM metatron.v_pqc_wire_ssh_classical
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY target_ip, target_port, target_label, weakness

UNION ALL

SELECT
    'auth_signing' AS crypto_role,
    'x509' AS protocol,
    fingerprint AS target_ip,
    toUInt16(0) AS target_port,
    certificate_subject AS target_label,
    non_pqc_reason AS weakness,
    count() AS observed_sessions_24h,
    max(Timestamp) AS last_seen
FROM metatron.v_pqc_wire_x509_classical
WHERE Timestamp >= now() - INTERVAL 24 HOUR
GROUP BY target_ip, target_label, weakness;

-- =============================================================================
-- 7. Canary & macOS Endpoint Views (reads otel.otel_logs)
-- =============================================================================
CREATE OR REPLACE VIEW metatron.v_canary_hits AS
SELECT
    Timestamp,
    ServiceName AS sensor_host,
    if(ResourceAttributes['metatron.canary'] != '', ResourceAttributes['metatron.canary'], LogAttributes['journald.unit.name']) AS canary_type,
    Body AS event_body,
    LogAttributes
FROM otel.otel_logs
WHERE ResourceAttributes['log.source'] = 'metatron_canary'
   OR LogAttributes['journald.unit.name'] IN ('sshesame-canary.service', 'responder-analyze-canary.service');

CREATE OR REPLACE VIEW metatron.v_macos_endpoint_events AS
SELECT
    Timestamp,
    ServiceName AS endpoint_host,
    ResourceAttributes['log.source'] AS telemetry_source,
    Body AS event_body,
    LogAttributes
FROM otel.otel_logs
WHERE ResourceAttributes['log.source'] IN ('macos_santa', 'macos_lulu');

-- =============================================================================
-- 8. Authoritative CISA KEV + FIRST.org EPSS v4 Vulnerability Intelligence
-- Populated by scripts/metatron-refresh-dicts.py (source: kev_epss) so the
-- air-gapped Metatron pod can enrich Trivy & host CVEs with zero internet egress.
-- =============================================================================
CREATE TABLE IF NOT EXISTS metatron.dict_kev_epss (
    cve_id String,
    in_cisa_kev UInt8 DEFAULT 0,
    date_added Date DEFAULT toDate('1970-01-01'),
    due_date Date DEFAULT toDate('1970-01-01'),
    ransomware_use LowCardinality(String) DEFAULT '',
    vendor_project String DEFAULT '',
    product String DEFAULT '',
    epss_v4 Float32 DEFAULT 0.0,
    epss_percentile Float32 DEFAULT 0.0,
    loaded_at DateTime64(3, 'UTC') DEFAULT now64(3)
) ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY cve_id;

CREATE OR REPLACE DICTIONARY metatron.kev_epss_dict (
    cve_id String,
    in_cisa_kev UInt8 DEFAULT 0,
    date_added Date DEFAULT '1970-01-01',
    due_date Date DEFAULT '1970-01-01',
    ransomware_use String DEFAULT '',
    epss_v4 Float32 DEFAULT 0.0,
    epss_percentile Float32 DEFAULT 0.0
)
PRIMARY KEY cve_id
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT cve_id, argMax(in_cisa_kev, loaded_at) AS in_cisa_kev, argMax(date_added, loaded_at) AS date_added, argMax(due_date, loaded_at) AS due_date, argMax(ransomware_use, loaded_at) AS ransomware_use, argMax(epss_v4, loaded_at) AS epss_v4, argMax(epss_percentile, loaded_at) AS epss_percentile FROM metatron.dict_kev_epss GROUP BY cve_id'))
LIFETIME(MIN 300 MAX 600)
LAYOUT(COMPLEX_KEY_HASHED());
