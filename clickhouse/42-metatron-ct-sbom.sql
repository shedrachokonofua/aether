-- Metatron Certificate Transparency (certspotter) & NixOS SBOM (sbomnix) schema.
-- Forward-only idempotent migration (CH-SAFE: never touches 11-* or 19-*).
-- Reconciled by nix/hosts/niobe/monitoring-stack/clickhouse.nix (`clickhouse-reconcile`).

CREATE DATABASE IF NOT EXISTS metatron;

-- =============================================================================
-- 1. Certificate Transparency Discoveries (SSLMate certspotter)
-- =============================================================================
-- Populated by certspotter.nix hook script on monitoring-stack watching
-- .shdr.ch and .attain.ing across Qualified/Usable/ReadOnly CT logs.
CREATE TABLE IF NOT EXISTS metatron.ct_cert_discoveries
(
    observed_at DateTime64(3, 'UTC') DEFAULT now64(3),
    event LowCardinality(String) DEFAULT 'discovered_cert' COMMENT 'discovered_cert | malformed_cert | error',
    watch_item LowCardinality(String) DEFAULT '' COMMENT 'Matched certspotter watchlist entry (e.g. .shdr.ch, .attain.ing)',
    dns_names Array(String) DEFAULT [] COMMENT 'All SAN + CN DNS names parsed from certspotter JSON',
    ip_addresses Array(String) DEFAULT [] COMMENT 'All SAN + CN IP addresses parsed from certspotter JSON',
    tbs_sha256 String DEFAULT '' COMMENT 'RFC 6962 TBSCertificate SHA-256 hex digest (stable across precert & leaf)',
    cert_sha256 String DEFAULT '' COMMENT 'DER certificate/precertificate SHA-256 hex fingerprint',
    pubkey_sha256 String DEFAULT '' COMMENT 'SPKI public key SHA-256 hex digest',
    serial String DEFAULT '' COMMENT 'Hex certificate serial number (advisory only)',
    subject_dn String DEFAULT '',
    issuer_dn String DEFAULT '',
    not_before Nullable(DateTime64(3, 'UTC')),
    not_after Nullable(DateTime64(3, 'UTC')),
    log_uri String DEFAULT '' COMMENT 'CT log URI where the entry was observed',
    entry_index UInt64 DEFAULT 0 COMMENT 'CT log Merkle tree leaf index',
    summary String DEFAULT '',
    parse_error String DEFAULT '',
    authorized UInt8 DEFAULT 0 COMMENT '1 if matched against known/authorized estate CA/SPKI baseline',
    raw_json String DEFAULT '{}' COMMENT 'Raw certspotter JSON metadata payload' CODEC(ZSTD(6))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (watch_item, observed_at, tbs_sha256, cert_sha256)
TTL toDateTime(observed_at) + INTERVAL 365 DAY;

-- =============================================================================
-- 2. Content-Addressed SBOM Blobs & Point-in-Time SBOM Snapshots (sbomnix)
-- =============================================================================
-- Idempotent definitions matching 27-metatron.sql so 42-* is self-contained
-- on both fresh and existing ClickHouse instances.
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

-- =============================================================================
-- 3. Views: Recent CT Discoveries & Latest SBOM Snapshot per Subject
-- =============================================================================
CREATE OR REPLACE VIEW metatron.v_ct_cert_discoveries_recent AS
SELECT
    observed_at,
    event,
    watch_item,
    dns_names,
    ip_addresses,
    tbs_sha256,
    cert_sha256,
    pubkey_sha256,
    subject_dn,
    issuer_dn,
    not_before,
    not_after,
    log_uri,
    entry_index,
    authorized,
    summary
FROM metatron.ct_cert_discoveries
WHERE observed_at >= now64(3) - INTERVAL 30 DAY
ORDER BY observed_at DESC;

CREATE OR REPLACE VIEW metatron.v_sbom_latest AS
WITH
    latest_snap AS (
        SELECT
            subject_name,
            argMax(target_name, observed_at) AS latest_target_name,
            max(observed_at) AS latest_observed_at,
            argMax(sbom_sha256, observed_at) AS latest_sbom_sha256,
            argMax(build_rev, observed_at) AS latest_build_rev,
            argMax(generator, observed_at) AS latest_generator,
            argMax(package_count, observed_at) AS latest_package_count
        FROM metatron.sbom_snapshots
        GROUP BY subject_name
    ),
    latest_blob AS (
        SELECT
            sbom_sha256,
            argMax(format, stored_at) AS latest_format,
            argMax(component_count, stored_at) AS latest_component_count,
            argMax(seaweedfs_key, stored_at) AS latest_seaweedfs_key,
            max(stored_at) AS latest_stored_at
        FROM metatron.sbom_blobs
        GROUP BY sbom_sha256
    )
SELECT
    s.subject_name AS subject_name,
    s.latest_target_name AS target_name,
    s.latest_observed_at AS observed_at,
    s.latest_sbom_sha256 AS sbom_sha256,
    s.latest_build_rev AS build_rev,
    s.latest_generator AS generator,
    s.latest_package_count AS package_count,
    b.latest_format AS format,
    b.latest_component_count AS component_count,
    b.latest_seaweedfs_key AS seaweedfs_key,
    b.latest_stored_at AS stored_at
FROM latest_snap AS s
LEFT JOIN latest_blob AS b ON b.sbom_sha256 = s.latest_sbom_sha256;
