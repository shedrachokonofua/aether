-- Proxmox host kernel events the "Proxmox Passthrough GPU Wedged" alert needs
-- (tofu/home/kubernetes/grafana/alerting/rules/infra-hosts.yml,
-- uid proxmox-passthrough-gpu-wedged), recorded at insert time.
--
-- Before 2026-12-06 that rule scanned 7 days of Proxmox host log text every
-- minute (about 20 GB per evaluation, ~1 TB/h) to find two kinds of rare
-- lines. This table keeps exactly those lines, so the rule reads a few rows
-- and returns the same answer.
--
-- kind:
--   'boot'      Body starts with 'Linux version ' (kernel banner at boot)
--   'gpu_error' Body contains 'after FLR; giving up',
--               'Unable to power on device, stuck in D3' or
--               'KVM internal error'
-- The predicates are the rule's own, unchanged (case-sensitive position /
-- startsWith on Body, ResourceAttributes instance_type = proxmox_host).
--
-- The view runs on every insert into otel.otel_logs and uses only
-- non-throwing functions: a failing view would fail the insert itself.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.proxmox_kernel_events (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    ServiceName LowCardinality(String) COMMENT 'Proxmox node (otel_logs ServiceName)',
    Kind LowCardinality(String) COMMENT 'boot | gpu_error',
    Body String CODEC(ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(Timestamp)
ORDER BY (ServiceName, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 90 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.proxmox_kernel_events_mv
TO aether.proxmox_kernel_events AS
SELECT
    Timestamp,
    ServiceName,
    if(startsWith(Body, 'Linux version '), 'boot', 'gpu_error') AS Kind,
    Body
FROM otel.otel_logs
WHERE ResourceAttributes['instance_type'] = 'proxmox_host'
  AND (position(Body, 'after FLR; giving up') > 0
       OR position(Body, 'Unable to power on device, stuck in D3') > 0
       OR position(Body, 'KVM internal error') > 0
       OR startsWith(Body, 'Linux version '));
