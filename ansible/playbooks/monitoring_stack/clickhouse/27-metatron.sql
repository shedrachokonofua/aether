-- Metatron Unified Post-Quantum Security, CBOM, NDR & Temporal Rewind Schema.
-- Numbered 27-* so it never collides with sibling branches' 24-address-identity.sql
-- and 24-k8s-flows.sql.
--
-- Idempotent DDL; reconciled by ansible/playbooks/monitoring_stack/site.yml
-- (tags: [clickhouse, metatron]).
--
-- Dictionary reader pattern (matches 24-address-identity.sql):
--   This ClickHouse server has NO `default` user. Every CLICKHOUSE-sourced
--   dictionary authenticates over HOST LOCAL as the dedicated read-only user
--   `metatron_dictionary` (IDENTIFIED WITH no_password HOST LOCAL SETTINGS
--   readonly = 1), which Caddy and remote LAN hosts cannot reach.

CREATE DATABASE IF NOT EXISTS metatron;

-- =============================================================================
-- Dedicated HOST LOCAL read-only dictionary reader user (NO `default` user!)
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
-- 1. Confidentiality Data Classes (loaded from config/data-classes.yml)
-- =============================================================================
-- Drives Queue 1 (HNDL Confidentiality Risk) weighting instead of a flat "% PQ".
--   public: 0y | ephemeral: 30d | personal: 10y | backups_secrets_recovery: 25y
CREATE TABLE IF NOT EXISTS metatron.data_classes
(
    class_id LowCardinality(String) COMMENT 'public | ephemeral | personal | backups_secrets_recovery',
    confidentiality_days UInt32 COMMENT '0 | 30 | 3650 | 9125',
    confidentiality_years Float32 COMMENT '0.0 | 0.082 | 10.0 | 25.0',
    hndl_weight Float32 COMMENT 'Base HNDL urgency multiplier for this class',
    surface_kind LowCardinality(String) COMMENT 'tunnel | bucket | host | service | repo | backup | secret | vlan',
    surface_pattern String COMMENT 'Matched estate surface, path, bucket, tunnel, or host glob',
    exposure_surface LowCardinality(String) COMMENT 'wan_public | wan_tunnel | offsite_backup | tailnet_shared | lan_internal | cluster_internal | local_at_rest',
    exposure_multiplier Float32 DEFAULT 1.0,
    description String DEFAULT '',
    policy_revision String DEFAULT '',
    loaded_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY (class_id, surface_kind, surface_pattern);

-- =============================================================================
-- 2. CycloneDX 1.7 CBOM & Post-Quantum Posture (4 Detection Layers)
-- =============================================================================
CREATE TABLE IF NOT EXISTS metatron.crypto_posture
(
    asset_key String COMMENT 'Stable asset endpoint/file key (e.g. host:home-gateway-stack:443, tunnel:wg:link, repo:so/aether/aether:tofu/oci/main.tf)',
    subject_name String DEFAULT '' COMMENT 'Optional join key to estate_updates / OpenGraph subject',
    target_name LowCardinality(String) DEFAULT '',
    detection_layer Enum8(
        'passive_wire' = 1,
        'active_probe' = 2,
        'host_tunnel' = 3,
        'static_cbom' = 4
    ),
    source_tool LowCardinality(String) COMMENT 'zeek-ssl | zeek-ssh | zeek-x509 | pq-prober | ssh-audit | jwks-scraper | metatron-probe | cbomkit',
    cbom_bom_ref String DEFAULT '' COMMENT 'CycloneDX 1.7 bom-ref identifier',
    crypto_role Enum8(
        'kex' = 1,
        'key_wrap' = 2,
        'payload' = 3,
        'signing' = 4
    ) COMMENT 'kex/key_wrap feed HNDL Queue 1; signing feeds Auth/Signing Queue 2',
    primitive LowCardinality(String) COMMENT 'kem | key-agree | ae | signature | pke | mac | hash | certificate | protocol',
    algorithm String COMMENT 'e.g. X25519MLKEM768, ML-KEM-1024, ML-DSA-87, x25519, ecdh-sha2-nistp256, ES256, RS256, age-x25519, BLAKE3-MAC',
    protocol_version LowCardinality(String) DEFAULT '' COMMENT 'TLSv1.3 | TLSv1.2 | SSH-2.0 | WireGuard-v1 | wg-v1-ts-pqh-v1 | OIDC-JWT | age-v1 | OpenBao-PKI',
    key_bits UInt16 DEFAULT 0,
    nist_quantum_level UInt8 DEFAULT 0 COMMENT '0 = classical, 1 = 128-bit sym/legacy PQ, 3 = ML-KEM-768/ML-DSA-65, 5 = ML-KEM-1024/ML-DSA-87',
    is_hybrid_pqc UInt8 DEFAULT 0,
    is_pure_pqc UInt8 DEFAULT 0,
    data_class LowCardinality(String) DEFAULT 'ephemeral' COMMENT 'public | ephemeral | personal | backups_secrets_recovery',
    confidentiality_years Float32 DEFAULT 0.082,
    exposure_surface LowCardinality(String) DEFAULT 'lan_internal',
    hndl_risk_score Float32 DEFAULT 0.0 COMMENT 'Lifetime-weighted HNDL risk score (0 for signing/public/PQC)',
    evidence_json String DEFAULT '{}' COMMENT 'CycloneDX 1.7 cryptoProperties evidence blob',
    observed_at DateTime64(3, 'UTC'),
    ingested_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (asset_key, crypto_role, detection_layer, observed_at)
TTL toDateTime(observed_at) + INTERVAL 365 DAY;

-- Queue 1: HNDL Confidentiality Risk (Urgent Today — KEX & at-rest key-wrap
-- carrying long-lived private data over WAN/offsite/shared surfaces).
CREATE OR REPLACE VIEW metatron.v_pqc_hndl_queue AS
WITH
    latest AS (
        SELECT
            asset_key,
            crypto_role,
            argMax(subject_name, observed_at) AS subject_name,
            argMax(target_name, observed_at) AS target_name,
            argMax(detection_layer, observed_at) AS detection_layer,
            argMax(source_tool, observed_at) AS source_tool,
            argMax(cbom_bom_ref, observed_at) AS cbom_bom_ref,
            argMax(primitive, observed_at) AS primitive,
            argMax(algorithm, observed_at) AS algorithm,
            argMax(protocol_version, observed_at) AS protocol_version,
            argMax(key_bits, observed_at) AS key_bits,
            argMax(nist_quantum_level, observed_at) AS nist_quantum_level,
            argMax(is_hybrid_pqc, observed_at) AS is_hybrid_pqc,
            argMax(data_class, observed_at) AS data_class,
            argMax(confidentiality_years, observed_at) AS confidentiality_years,
            argMax(exposure_surface, observed_at) AS exposure_surface,
            argMax(hndl_risk_score, observed_at) AS stored_hndl_risk_score,
            max(observed_at) AS last_observed_at
        FROM metatron.crypto_posture
        WHERE crypto_role IN ('kex', 'key_wrap')
        GROUP BY asset_key, crypto_role
    )
SELECT
    asset_key,
    subject_name,
    target_name,
    crypto_role,
    detection_layer,
    source_tool,
    cbom_bom_ref,
    primitive,
    algorithm,
    protocol_version,
    key_bits,
    nist_quantum_level,
    is_hybrid_pqc,
    data_class,
    confidentiality_years,
    exposure_surface,
    if(
        stored_hndl_risk_score > 0,
        stored_hndl_risk_score,
        round(
            confidentiality_years * multiIf(
                exposure_surface = 'wan_public', 4.0,
                exposure_surface = 'wan_tunnel', 3.5,
                exposure_surface = 'offsite_backup', 3.5,
                exposure_surface = 'tailnet_shared', 2.5,
                exposure_surface = 'lan_internal', 1.0,
                exposure_surface = 'cluster_internal', 0.75,
                exposure_surface = 'local_at_rest', 0.5,
                1.0
            ),
            2
        )
    ) AS effective_hndl_risk_score,
    last_observed_at
FROM latest
WHERE nist_quantum_level = 0
  AND confidentiality_years > 0
ORDER BY effective_hndl_risk_score DESC, confidentiality_years DESC, asset_key ASC;

-- Queue 2: Auth & Signing CNSA 2.0 Readiness (Forge-at-attack-time: OIDC JWTs,
-- X.509 leaf/CA certs, SSH host/user CAs — tracked without burying HNDL risk).
CREATE OR REPLACE VIEW metatron.v_pqc_signing_queue AS
WITH
    latest AS (
        SELECT
            asset_key,
            crypto_role,
            argMax(subject_name, observed_at) AS subject_name,
            argMax(target_name, observed_at) AS target_name,
            argMax(detection_layer, observed_at) AS detection_layer,
            argMax(source_tool, observed_at) AS source_tool,
            argMax(cbom_bom_ref, observed_at) AS cbom_bom_ref,
            argMax(primitive, observed_at) AS primitive,
            argMax(algorithm, observed_at) AS algorithm,
            argMax(protocol_version, observed_at) AS protocol_version,
            argMax(key_bits, observed_at) AS key_bits,
            argMax(nist_quantum_level, observed_at) AS nist_quantum_level,
            argMax(data_class, observed_at) AS data_class,
            argMax(exposure_surface, observed_at) AS exposure_surface,
            max(observed_at) AS last_observed_at
        FROM metatron.crypto_posture
        WHERE crypto_role = 'signing'
        GROUP BY asset_key, crypto_role
    )
SELECT
    asset_key,
    subject_name,
    target_name,
    detection_layer,
    source_tool,
    cbom_bom_ref,
    primitive,
    algorithm,
    protocol_version,
    key_bits,
    nist_quantum_level,
    data_class,
    exposure_surface,
    multiIf(
        exposure_surface = 'wan_public', 1,
        exposure_surface = 'wan_tunnel', 2,
        exposure_surface = 'tailnet_shared', 3,
        exposure_surface = 'lan_internal', 4,
        5
    ) AS priority_tier,
    last_observed_at
FROM latest
WHERE nist_quantum_level < 3
ORDER BY priority_tier ASC, nist_quantum_level ASC, asset_key ASC;

-- Regression Guard: alerts immediately whenever an asset that previously
-- achieved NIST Quantum Level >= 3 regresses back to classical (level 0).
CREATE OR REPLACE VIEW metatron.v_pqc_regressions AS
SELECT
    asset_key,
    crypto_role,
    argMax(subject_name, observed_at) AS subject_name,
    argMax(target_name, observed_at) AS target_name,
    max(nist_quantum_level) AS best_historical_nist_level,
    argMaxIf(algorithm, observed_at, nist_quantum_level >= 3) AS previous_pqc_algorithm,
    maxIf(observed_at, nist_quantum_level >= 3) AS last_pqc_observed_at,
    argMax(nist_quantum_level, observed_at) AS current_nist_level,
    argMax(algorithm, observed_at) AS current_algorithm,
    argMax(protocol_version, observed_at) AS current_protocol_version,
    argMax(source_tool, observed_at) AS current_source_tool,
    max(observed_at) AS regressed_at
FROM metatron.crypto_posture
GROUP BY asset_key, crypto_role
HAVING best_historical_nist_level >= 3
   AND current_nist_level = 0;

-- =============================================================================
-- 3. Temporal Rewind (Day-1 ASOF JOIN Foundation — TTL 120 DAY >= 90d Zeek)
-- =============================================================================

-- Append-only IP/MAC/device identity intervals so historical Zeek flows join
-- to who actually held an IP at flow timestamp, even after DHCP reassignment
-- or host retirement.
CREATE TABLE IF NOT EXISTS metatron.identity_history
(
    ip IPv4,
    prefix String COMMENT 'CIDR prefix (e.g. 10.0.6.37/32)',
    mac String DEFAULT '',
    device_name String DEFAULT '',
    label String DEFAULT 'unknown',
    kind LowCardinality(String) DEFAULT 'unknown',
    zone LowCardinality(String) DEFAULT '',
    vlan UInt16 DEFAULT 0,
    segment LowCardinality(String) DEFAULT '',
    vendor LowCardinality(String) DEFAULT '',
    source LowCardinality(String) DEFAULT '',
    tailscale_node_id String DEFAULT '',
    valid_from DateTime64(3, 'UTC'),
    valid_to Nullable(DateTime64(3, 'UTC')),
    observed_at DateTime64(3, 'UTC')
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (ip, observed_at)
TTL toDateTime(observed_at) + INTERVAL 120 DAY;

-- Append-only Tailscale peer intervals synced from the Tailscale API
-- (populated by scripts/metatron-sync-tailscale.py across shared tailscale0 & admin tsadmin0).
-- Authoritative definition shared by Temporal Rewind (v_rewind_coverage),
-- v_tailscale_classical_fallback (28-metatron-zeek-pqc-enrichment.sql), and Grafana.
CREATE TABLE IF NOT EXISTS metatron.tailscale_devices_history
(
    observed_at DateTime64(3, 'UTC'),
    device_id String DEFAULT '',
    node_id String DEFAULT '',
    tailscale_ip String,
    tailscale_ipv6 String DEFAULT '',
    hostname String DEFAULT '',
    device_name String DEFAULT '',
    node_name String ALIAS if(hostname != '', hostname, device_name),
    user_login String DEFAULT '',
    os LowCardinality(String) DEFAULT '',
    client_version String DEFAULT '',
    tags Array(String) DEFAULT [],
    is_external UInt8 DEFAULT 0,
    authorized UInt8 DEFAULT 1,
    online UInt8 DEFAULT 1,
    key_expiry_disabled UInt8 DEFAULT 0,
    hybrid_pq_capable UInt8 DEFAULT 0 COMMENT '1 if client_version >= 1.106.3 (ML-KEM-768 hybrid WireGuard capable)',
    hybrid_pq_active UInt8 DEFAULT 0 COMMENT '1 if live gateway status reports wg-v1-ts-pqh-v1 / hybrid-pq',
    wireguard_protocol LowCardinality(String) DEFAULT 'unknown' COMMENT 'wg-v1-ts-pqh-v1, classical, or unknown',
    pq_evidence_source LowCardinality(String) DEFAULT 'version_inferred' COMMENT 'peer_status or version_inferred',
    pq_mode LowCardinality(String) MATERIALIZED if(
        hybrid_pq_active = 1 OR (hybrid_pq_capable = 1 AND wireguard_protocol IN ('wg-v1-ts-pqh-v1', 'unknown')),
        'hybrid-pq',
        'classical'
    ),
    last_seen DateTime64(3, 'UTC') DEFAULT observed_at
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (tailscale_ip, observed_at)
TTL toDateTime(observed_at) + INTERVAL 400 DAY;

CREATE OR REPLACE VIEW metatron.v_tailscale_devices_current AS
SELECT
    prefix,
    tailscale_ip,
    device_id,
    node_id,
    hostname,
    device_name,
    user_login,
    os,
    client_version,
    tags_csv,
    is_external,
    authorized,
    online,
    hybrid_pq_capable,
    hybrid_pq_active,
    wireguard_protocol,
    pq_mode,
    latest_observed_at AS observed_at,
    last_seen
FROM (
    SELECT
        concat(tailscale_ip, '/32') AS prefix,
        tailscale_ip,
        argMax(device_id, observed_at) AS device_id,
        argMax(node_id, observed_at) AS node_id,
        argMax(hostname, observed_at) AS hostname,
        argMax(device_name, observed_at) AS device_name,
        argMax(user_login, observed_at) AS user_login,
        argMax(os, observed_at) AS os,
        argMax(client_version, observed_at) AS client_version,
        arrayStringConcat(argMax(tags, observed_at), ',') AS tags_csv,
        argMax(is_external, observed_at) AS is_external,
        argMax(authorized, observed_at) AS authorized,
        argMax(online, observed_at) AS online,
        argMax(hybrid_pq_capable, observed_at) AS hybrid_pq_capable,
        argMax(hybrid_pq_active, observed_at) AS hybrid_pq_active,
        argMax(wireguard_protocol, observed_at) AS wireguard_protocol,
        argMax(pq_mode, observed_at) AS pq_mode,
        max(observed_at) AS latest_observed_at,
        argMax(last_seen, observed_at) AS last_seen
    FROM metatron.tailscale_devices_history
    WHERE tailscale_ip != ''
    GROUP BY tailscale_ip
);

-- Live dictionary for 1-call Tailscale peer attribution in Zeek/Suricata queries:
--   SELECT dictGet('metatron.tailscale_devices_dict', 'hostname', toIPv4('100.x.y.z'))
CREATE OR REPLACE DICTIONARY metatron.tailscale_devices_dict
(
    prefix String,
    tailscale_ip String DEFAULT '',
    device_id String DEFAULT '',
    hostname String DEFAULT '',
    device_name String DEFAULT '',
    user_login String DEFAULT '',
    os String DEFAULT '',
    client_version String DEFAULT '',
    tags_csv String DEFAULT '',
    is_external UInt8 DEFAULT 0,
    authorized UInt8 DEFAULT 0,
    online UInt8 DEFAULT 0,
    hybrid_pq_capable UInt8 DEFAULT 0,
    hybrid_pq_active UInt8 DEFAULT 0,
    wireguard_protocol String DEFAULT 'unknown',
    pq_mode String DEFAULT 'unknown'
)
PRIMARY KEY prefix
SOURCE(CLICKHOUSE(
    USER 'metatron_dictionary' PASSWORD ''
    QUERY 'SELECT prefix, tailscale_ip, device_id, hostname, device_name, user_login, os, client_version, tags_csv, is_external, authorized, online, hybrid_pq_capable, hybrid_pq_active, wireguard_protocol, pq_mode FROM metatron.v_tailscale_devices_current'
))
LIFETIME(MIN 120 MAX 300)
LAYOUT(IP_TRIE());

-- Content-addressed SBOM blobs (deduplicated across identical host/image builds).
-- Retained 365 days so every 120-day sbom_snapshots pointer resolves cleanly.
CREATE TABLE IF NOT EXISTS metatron.sbom_blobs
(
    sbom_sha256 FixedString(64) COMMENT 'SHA-256 hex digest of canonical SBOM document',
    format LowCardinality(String) COMMENT 'cyclonedx-1.7 | cyclonedx-1.6 | spdx-2.3',
    component_count UInt32 DEFAULT 0,
    sbom_json String COMMENT 'Canonical CycloneDX/SPDX JSON or compact component index' CODEC(ZSTD(6)),
    seaweedfs_key String DEFAULT '' COMMENT 'Optional SeaweedFS S3 object key in metatron-artifacts',
    stored_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(stored_at)
ORDER BY sbom_sha256
TTL toDateTime(stored_at) + INTERVAL 365 DAY;

-- Append-only point-in-time SBOM pointers for ASOF JOIN Temporal Rewind:
--   ASOF JOIN metatron.sbom_snapshots AS sb
--     ON sb.subject_name = host AND flow.Timestamp >= sb.observed_at
CREATE TABLE IF NOT EXISTS metatron.sbom_snapshots
(
    subject_name String COMMENT 'Stable subject name matching estate_updates (R3)',
    target_name LowCardinality(String),
    observed_at DateTime64(3, 'UTC'),
    sbom_sha256 FixedString(64),
    build_rev String DEFAULT '' COMMENT 'NixOS derivation/nixpkgs rev, container digest, or OS build id',
    generator LowCardinality(String) COMMENT 'sbomnix | trivy | kubescape | cbomkit | fleet',
    package_count UInt32 DEFAULT 0
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (subject_name, observed_at)
TTL toDateTime(observed_at) + INTERVAL 120 DAY;

-- External / optional telemetry checkpoints (e.g. aether.k8s_flows before merge,
-- Android PERSONAL_WG rollout date, macOS Santa/LuLu onboarding, per-host SBOM
-- start dates) so v_rewind_coverage honestly surfaces every blind spot.
CREATE TABLE IF NOT EXISTS metatron.rewind_source_checkpoints
(
    source_name LowCardinality(String),
    source_table String DEFAULT '',
    target_rewind_days UInt16 DEFAULT 90,
    earliest_ts Nullable(DateTime64(3, 'UTC')),
    latest_ts Nullable(DateTime64(3, 'UTC')),
    row_count UInt64 DEFAULT 0,
    coverage_note String DEFAULT '',
    updated_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(updated_at)
ORDER BY source_name;

-- Ready-to-run Temporal Rewind coverage & gap boundary report.
-- Queries guaranteed local ClickHouse tables live + merges optional/external
-- source checkpoints so absence of hits is NEVER mistaken for proof of innocence.
CREATE OR REPLACE VIEW metatron.v_rewind_coverage AS
WITH
    live_sources AS (
        SELECT
            'zeek.conn' AS source_name,
            'zeek.conn' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'LAN & mirrored Zeek L3/L4 connections' AS coverage_note
        FROM zeek.conn
        UNION ALL
        SELECT
            'zeek.dns' AS source_name,
            'zeek.dns' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Zeek DNS query/answer logs' AS coverage_note
        FROM zeek.dns
        UNION ALL
        SELECT
            'zeek.ssl' AS source_name,
            'zeek.ssl' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Zeek TLS SNI / JA4 / curve handshakes' AS coverage_note
        FROM zeek.ssl
        UNION ALL
        SELECT
            'zeek.ssh' AS source_name,
            'zeek.ssh' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Zeek SSH sessions & KEX telemetry' AS coverage_note
        FROM zeek.ssh
        UNION ALL
        SELECT
            'suricata.alert' AS source_name,
            'suricata.alert' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'VyOS Suricata IDS alerts' AS coverage_note
        FROM suricata.alert
        UNION ALL
        SELECT
            'aether.tailnet_gateway_flows' AS source_name,
            'aether.tailnet_gateway_flows' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Tailscale pre-NAT gateway connections (tsadmin0 + tailscale0)' AS coverage_note
        FROM aether.tailnet_gateway_flows
        UNION ALL
        SELECT
            'otel.otel_logs' AS source_name,
            'otel.otel_logs' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, toDateTime64(min(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, toDateTime64(max(Timestamp), 3, 'UTC'), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Host/K8s/router OTLP logs (120d TTL)' AS coverage_note
        FROM otel.otel_logs
        UNION ALL
        SELECT
            'estate_updates.observations' AS source_name,
            'estate_updates.observations' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, min(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, max(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Point-in-time package/OS/kernel versions (120d TTL)' AS coverage_note
        FROM estate_updates.observations
        UNION ALL
        SELECT
            'metatron.identity_history' AS source_name,
            'metatron.identity_history' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, min(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, max(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Append-only IP/MAC/device identity intervals (120d TTL)' AS coverage_note
        FROM metatron.identity_history
        UNION ALL
        SELECT
            'metatron.tailscale_devices_history' AS source_name,
            'metatron.tailscale_devices_history' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, min(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, max(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Append-only Tailscale peer intervals (120d TTL)' AS coverage_note
        FROM metatron.tailscale_devices_history
        UNION ALL
        SELECT
            'metatron.sbom_snapshots' AS source_name,
            'metatron.sbom_snapshots' AS source_table,
            toUInt16(90) AS target_rewind_days,
            if(count() > 0, min(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS earliest_ts,
            if(count() > 0, max(observed_at), CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS latest_ts,
            count() AS row_count,
            'Content-addressed SBOM history for ASOF JOIN (120d TTL)' AS coverage_note
        FROM metatron.sbom_snapshots
        UNION ALL
        SELECT
            source_name,
            argMax(source_table, updated_at) AS source_table,
            argMax(target_rewind_days, updated_at) AS target_rewind_days,
            argMax(earliest_ts, updated_at) AS earliest_ts,
            argMax(latest_ts, updated_at) AS latest_ts,
            argMax(row_count, updated_at) AS row_count,
            argMax(coverage_note, updated_at) AS coverage_note
        FROM metatron.rewind_source_checkpoints
        GROUP BY source_name
    )
SELECT
    source_name,
    source_table,
    target_rewind_days,
    earliest_ts,
    latest_ts,
    row_count,
    if(earliest_ts IS NULL, toInt32(0), greatest(toInt32(0), toInt32(dateDiff('day', earliest_ts, now())))) AS covered_days,
    if(
        earliest_ts IS NULL,
        toInt32(target_rewind_days),
        greatest(toInt32(0), toInt32(target_rewind_days) - toInt32(dateDiff('day', earliest_ts, now())))
    ) AS gap_days,
    if(latest_ts IS NULL, toInt64(-1), dateDiff('hour', latest_ts, now())) AS freshness_lag_hours,
    multiIf(
        row_count = 0 OR earliest_ts IS NULL, 'EMPTY',
        latest_ts IS NOT NULL AND dateDiff('hour', latest_ts, now()) > 24, 'STALE',
        dateDiff('day', earliest_ts, now()) >= target_rewind_days, 'FULL_90D',
        'PARTIAL'
    ) AS coverage_status,
    coverage_note
FROM live_sources;

-- =============================================================================
-- 4. Phase-2 Shadow Policy: Device Sessions & Permissions Receipts
-- =============================================================================
CREATE TABLE IF NOT EXISTS metatron.device_sessions
(
    session_id UUID,
    device_identity String COMMENT 'Stable device name or MAC from network.identity',
    device_mac String DEFAULT '',
    device_ip Nullable(IPv4),
    vlan UInt16 DEFAULT 0,
    function_label Enum8(
        'unlabeled' = 0,
        'pairing' = 1,
        'ordinary_use' = 2,
        'firmware_update' = 3,
        'maintenance' = 4,
        'quarantined' = 5
    ) DEFAULT 'unlabeled',
    labeled_by LowCardinality(String) DEFAULT 'operator',
    started_at DateTime64(3, 'UTC'),
    ended_at Nullable(DateTime64(3, 'UTC')),
    notes String DEFAULT '',
    created_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(created_at)
ORDER BY (device_identity, started_at, session_id)
TTL toDateTime(started_at) + INTERVAL 365 DAY;

CREATE TABLE IF NOT EXISTS metatron.permissions_receipts
(
    receipt_id UUID,
    device_identity String,
    session_id Nullable(UUID),
    function_label LowCardinality(String),
    dns_fqdns Array(String) DEFAULT [],
    dns_apexes Array(String) DEFAULT [],
    tls_snis Array(String) DEFAULT [],
    ja4_fingerprints Array(String) DEFAULT [],
    l4_destinations Array(String) DEFAULT [] COMMENT 'Port/proto tuples (e.g. tcp/443, udp/123) — never raw IP pinning',
    local_mdns_ssdp_peers Array(String) DEFAULT [],
    proposed_adguard_rules Array(String) DEFAULT [] COMMENT 'Per-client $client= DNS rules',
    proposed_vyos_rules Array(String) DEFAULT [] COMMENT 'Forced-DNS & L4/ASN/east-west nftables rules',
    shadow_replay_window_days UInt16 DEFAULT 30,
    shadow_would_block_flows UInt64 DEFAULT 0,
    shadow_normal_use_blocked UInt64 DEFAULT 0,
    shadow_summary String DEFAULT '',
    enforcement_state Enum8(
        'observed' = 1,
        'shadow' = 2,
        'enforced' = 3,
        'expired' = 4,
        'reverted' = 5
    ) DEFAULT 'observed',
    enforced_at Nullable(DateTime64(3, 'UTC')),
    expires_at Nullable(DateTime64(3, 'UTC')) COMMENT 'Expiring enforcement lease (e.g. 24h / 7d)',
    updated_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(updated_at)
ORDER BY (device_identity, receipt_id)
TTL toDateTime(updated_at) + INTERVAL 365 DAY;

-- =============================================================================
-- 5. Replayable SOC Decision Ledger (beenuar/AiSOC pattern)
-- =============================================================================
CREATE TABLE IF NOT EXISTS metatron.triage_ledger
(
    decision_id UUID,
    incident_key FixedString(64),
    created_at DateTime64(3, 'UTC'),
    device_identity String DEFAULT '',
    src_ip Nullable(IPv4),
    dst_ip Nullable(IPv4),
    dst_domain String DEFAULT '',
    vlan UInt16 DEFAULT 0,
    zone LowCardinality(String) DEFAULT '',
    tcell_score Float32 DEFAULT 0.0 COMMENT 'Slips T-Cell multi-signal danger accumulator score',
    signal_types Array(LowCardinality(String)) DEFAULT [] COMMENT 'novel_asn | ja4_drift | ja4d_drift | rita_beacon | threatfox | tor_exit | sshesame | doh_bypass',
    triage_tier LowCardinality(String) COMMENT 'deterministic | local_qwen | cloud_llm | human',
    model_id LowCardinality(String) DEFAULT '',
    verdict Enum8(
        'benign' = 1,
        'suspicious' = 2,
        'malicious' = 3,
        'false_positive' = 4,
        'escalated' = 5
    ),
    confidence Float32 DEFAULT 0.0,
    summary String DEFAULT '',
    enrichment_json String DEFAULT '{}' COMMENT 'Snapshot of Shodan InternetDB, GreyNoise, AbuseIPDB, ThreatFox',
    evidence_refs Array(String) DEFAULT [],
    containment_action LowCardinality(String) DEFAULT 'none' COMMENT 'none | iot_auto_quarantine | ntfy_approval_pending | adguard_block | vyos_quarantine | cilium_quarantine | reverted',
    containment_reversible UInt8 DEFAULT 1,
    reverted_at Nullable(DateTime64(3, 'UTC')),
    operator_feedback LowCardinality(String) DEFAULT '',
    replay_prompt_hash FixedString(64) DEFAULT ''
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(created_at)
ORDER BY (created_at, device_identity, decision_id)
TTL toDateTime(created_at) + INTERVAL 365 DAY;

-- =============================================================================
-- 6. 3-Tier Continuous Purple-Team Scorecard (L1 Telemetry / L2 Detection / L3 Prevention)
-- =============================================================================
CREATE TABLE IF NOT EXISTS metatron.purple_scorecard
(
    exercise_id UUID,
    executed_at DateTime64(3, 'UTC'),
    framework LowCardinality(String) COMMENT 'atomic-red-team | stratus-red-team | edge-canary | badpods | tailscale-guest-probe',
    technique_id LowCardinality(String) COMMENT 'MITRE ATT&CK technique id (e.g. T1046, T1552.007)',
    scenario_name String,
    target_plane LowCardinality(String) COMMENT 'edge | lan_iot | tailnet | k8s | cloud_identity | workstation',
    expected_sensor LowCardinality(String) COMMENT 'zeek | suricata | hubble | tetragon | santa | crowdsec | kyverno | cloud-audit',
    l1_telemetry_pass UInt8 DEFAULT 0 COMMENT 'L1: Expected telemetry arrived in ClickHouse',
    l1_event_latency_ms UInt32 DEFAULT 0,
    l2_detection_pass UInt8 DEFAULT 0 COMMENT 'L2: Alert rule fired within SLO',
    l2_alert_rule LowCardinality(String) DEFAULT '',
    l2_mttd_seconds UInt32 DEFAULT 0,
    l3_prevention_pass UInt8 DEFAULT 0 COMMENT 'L3: Active control blocked the unexempt canary',
    l3_enforcer LowCardinality(String) DEFAULT '',
    reverted_cleanly UInt8 DEFAULT 1,
    cicada_mr_url String DEFAULT '' COMMENT 'Auto-drafted Detection-as-Code MR if a silent gap was found',
    evidence_json String DEFAULT '{}'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(executed_at)
ORDER BY (executed_at, target_plane, technique_id, exercise_id)
TTL toDateTime(executed_at) + INTERVAL 730 DAY;

-- =============================================================================
-- 7. Ten Free ClickHouse Enrichment Dictionaries
-- =============================================================================
-- Owned in 28-metatron-zeek-pqc-enrichment.sql (single source of truth matching
-- scripts/metatron-refresh-dicts.py): metatron.ipinfo_asn_dict, ja4db_dict,
-- ieee_oui_dict, doh_providers_dict, abusech_ioc_dict, tor_exits_dict,
-- spamhaus_drop_dict, firehol_dict, tranco_top1m_dict, cloud_ip_ranges_dict.
