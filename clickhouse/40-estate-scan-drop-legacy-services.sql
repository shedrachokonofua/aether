-- Drop the legacy estate_scan.services table superseded by
-- estate_scan.service_observations (19-estate-scan-service-observations.sql).
-- Migration 004_drop_legacy_services; immutable forward migration (CH-SAFE).
-- Never modify 11-estate-scan-schema.sql or 19-estate-scan-service-observations.sql
-- bytes (their SHA-256 checksums are verified by clickhouse-reconcile).

DROP TABLE IF EXISTS estate_scan.services;
