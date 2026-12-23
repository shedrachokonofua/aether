-- Log lines the minute-by-minute log alert rules count, kept at insert time
-- (2026-12-08, ClickHouse read-volume work).
--
-- otel.otel_logs is ordered by (toStartOfFiveMinutes(Timestamp), ServiceName,
-- Timestamp). Each of these rules filtered on a map key (or ServiceName plus
-- a map key) and a Body test over its whole window, so each evaluation read
-- ResourceAttributes/LogAttributes/Body for every log line of the last 10 to
-- 60 minutes (20 to 80 MB, every minute) to find a handful of lines. This
-- table keeps one row per matching line (one per kind, if a line matched
-- two), with the fields the rules group by, so the rules count the same rows.
--
-- Kind and the rule it answers (tofu/k8s-platform/grafana_assets/alerting/rules/):
--   jellyfin_invalid_stream    jellyfin-gelato-stream-failures (infra-services.yml)
--   jellyfin_sync_no_streams   jellyfin-gelato-no-streams (infra-services.yml)
--   csi_sock_failed_mount      csi-node-plugin-unreachable (infra-k8s.yml)
--   psa_rejected               k8s-pod-rejected-psa (infra-k8s.yml)
--   mesh_identity_error        mesh-identity-signing-failure (infra-k8s.yml)
--   cloudflare_dns_or_zone     cloud-audit-cloudflare-dns-or-zone (cloud-audit.yml)
--   openbao_audit_device_error openbao-audit-device-error (openbao.yml)
--   keycloak_login_error       keycloak-login-failure-burst (infra-security.yml)
--   talos_oom_kill             talos-oom-sweep-detected (infra-k8s.yml; node = ServiceName,
--                              fed by aether.alert_log_hits_talos_mv, 5-minute window, no backfill)
-- The predicates are the rules' own, unchanged. A rule that changes its
-- predicate changes it here first (and backfills).
--
-- Also in this file:
--   aether.talos_kmsg_last_seen     latest talos-kmsg timestamp per node (no TTL),
--                                   fed by aether.talos_kmsg_last_seen_mv and an
--                                   executable 7-day seed INSERT (safe to re-run
--                                   because readers take max(last_seen) GROUP BY node).
--                                   Read by talos-kernel-logs-missing (infra-k8s.yml).
--
-- A deploy does not run this file. clickhouse-reconcile.service runs it (and
-- the seed INSERT) only when someone starts the service.
--
-- Two days kept in aether.alert_log_hits; the longest rule window is one hour.
-- All views run on every insert into otel.otel_logs and use only non-throwing
-- functions (map lookups, startsWith, position, match with a constant pattern,
-- JSONExtractString): a failing view would fail the insert itself. In
-- alert_log_hits_mv, a line matching no kind yields an empty arrayJoin and no row.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.alert_log_hits (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    Kind LowCardinality(String),
    node String COMMENT 'csi_sock_failed_mount: Body object.reportingInstance',
    k8s_namespace_name String COMMENT 'psa_rejected: ResourceAttributes k8s.namespace.name',
    aether_tier String COMMENT 'psa_rejected: ResourceAttributes aether.tier',
    aether_owner String COMMENT 'psa_rejected: ResourceAttributes aether.owner',
    aether_criticality String COMMENT 'psa_rejected: ResourceAttributes aether.criticality'
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY (Kind, Timestamp)
TTL toDateTime(Timestamp) + INTERVAL 2 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_log_hits_mv
TO aether.alert_log_hits AS
SELECT
    Timestamp,
    arrayJoin(arrayFilter(x -> x != '', [
        if(ResourceAttributes['k8s.namespace.name'] = 'jellyfin'
           AND positionCaseInsensitive(Body, 'Invalid stream, skipping') > 0, 'jellyfin_invalid_stream', ''),
        if(ResourceAttributes['k8s.namespace.name'] = 'jellyfin'
           AND match(Body, 'SyncStreams finished .* streams=0'), 'jellyfin_sync_no_streams', ''),
        if(LogAttributes['event.domain'] = 'k8s' AND ResourceAttributes['k8s.cluster.name'] = 'aether-k8s'
           AND JSONExtractString(Body, 'object', 'reason') = 'FailedMount'
           AND positionCaseInsensitive(JSONExtractString(Body, 'object', 'note'), 'csi.sock') > 0, 'csi_sock_failed_mount', ''),
        if(LogAttributes['event.domain'] = 'k8s' AND ResourceAttributes['k8s.cluster.name'] = 'aether-k8s'
           AND JSONExtractString(Body, 'object', 'reason') = 'FailedCreate'
           AND positionCaseInsensitive(JSONExtractString(Body, 'object', 'note'), 'violates PodSecurity') > 0, 'psa_rejected', ''),
        if(ResourceAttributes['k8s.namespace.name'] = 'istio-system' AND ResourceAttributes['k8s.container.name'] = 'istio-proxy'
           AND positionCaseInsensitive(Body, 'identity error') > 0, 'mesh_identity_error', ''),
        if(ServiceName = 'vigil' AND ResourceAttributes['provider'] = 'cloudflare'
           AND JSONExtractString(Body, 'event_source') IN ('dns_record', 'zone'), 'cloudflare_dns_or_zone', ''),
        if(ResourceAttributes['host.name'] = 'openbao' AND JSONExtractString(Body, '_SYSTEMD_UNIT') = 'openbao.service'
           AND JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@level') IN ('error', 'warn')
           AND (JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@module') = 'audit'
                OR positionCaseInsensitive(JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@message'), 'audit') > 0),
           'openbao_audit_device_error', ''),
        if(ServiceName = 'keycloak' AND LogAttributes['log.file.name'] = 'keycloak.log'
           AND position(Body, 'LOGIN_ERROR') > 0, 'keycloak_login_error', '')
    ])) AS Kind,
    if(Kind = 'csi_sock_failed_mount', JSONExtractString(Body, 'object', 'reportingInstance'), '') AS node,
    if(Kind = 'psa_rejected', ResourceAttributes['k8s.namespace.name'], '') AS k8s_namespace_name,
    if(Kind = 'psa_rejected', ResourceAttributes['aether.tier'], '') AS aether_tier,
    if(Kind = 'psa_rejected', ResourceAttributes['aether.owner'], '') AS aether_owner,
    if(Kind = 'psa_rejected', ResourceAttributes['aether.criticality'], '') AS aether_criticality
FROM otel.otel_logs;

-- One-time backfill, run by hand once right after the view above exists and
-- before the rules switch to this table: the view only sees lines inserted
-- after it was created. Two hours covers the longest rule window (1 h). The
-- upper bound is the view's creation time; lines stamped before it but
-- inserted after it land twice, which can raise a count for at most the
-- rule's window (one hour) after the backfill.
--
-- INSERT INTO aether.alert_log_hits
-- SELECT * FROM (
-- SELECT
--     Timestamp,
--     arrayJoin(arrayFilter(x -> x != '', [
--         if(ResourceAttributes['k8s.namespace.name'] = 'jellyfin'
--            AND positionCaseInsensitive(Body, 'Invalid stream, skipping') > 0, 'jellyfin_invalid_stream', ''),
--         if(ResourceAttributes['k8s.namespace.name'] = 'jellyfin'
--            AND match(Body, 'SyncStreams finished .* streams=0'), 'jellyfin_sync_no_streams', ''),
--         if(LogAttributes['event.domain'] = 'k8s' AND ResourceAttributes['k8s.cluster.name'] = 'aether-k8s'
--            AND JSONExtractString(Body, 'object', 'reason') = 'FailedMount'
--            AND positionCaseInsensitive(JSONExtractString(Body, 'object', 'note'), 'csi.sock') > 0, 'csi_sock_failed_mount', ''),
--         if(LogAttributes['event.domain'] = 'k8s' AND ResourceAttributes['k8s.cluster.name'] = 'aether-k8s'
--            AND JSONExtractString(Body, 'object', 'reason') = 'FailedCreate'
--            AND positionCaseInsensitive(JSONExtractString(Body, 'object', 'note'), 'violates PodSecurity') > 0, 'psa_rejected', ''),
--         if(ResourceAttributes['k8s.namespace.name'] = 'istio-system' AND ResourceAttributes['k8s.container.name'] = 'istio-proxy'
--            AND positionCaseInsensitive(Body, 'identity error') > 0, 'mesh_identity_error', ''),
--         if(ServiceName = 'vigil' AND ResourceAttributes['provider'] = 'cloudflare'
--            AND JSONExtractString(Body, 'event_source') IN ('dns_record', 'zone'), 'cloudflare_dns_or_zone', ''),
--         if(ResourceAttributes['host.name'] = 'openbao' AND JSONExtractString(Body, '_SYSTEMD_UNIT') = 'openbao.service'
--            AND JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@level') IN ('error', 'warn')
--            AND (JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@module') = 'audit'
--                 OR positionCaseInsensitive(JSONExtractString(JSONExtractString(Body, 'MESSAGE'), '@message'), 'audit') > 0),
--            'openbao_audit_device_error', ''),
--         if(ServiceName = 'keycloak' AND LogAttributes['log.file.name'] = 'keycloak.log'
--            AND position(Body, 'LOGIN_ERROR') > 0, 'keycloak_login_error', '')
--     ])) AS Kind,
--     if(Kind = 'csi_sock_failed_mount', JSONExtractString(Body, 'object', 'reportingInstance'), '') AS node,
--     if(Kind = 'psa_rejected', ResourceAttributes['k8s.namespace.name'], '') AS k8s_namespace_name,
--     if(Kind = 'psa_rejected', ResourceAttributes['aether.tier'], '') AS aether_tier,
--     if(Kind = 'psa_rejected', ResourceAttributes['aether.owner'], '') AS aether_owner,
--     if(Kind = 'psa_rejected', ResourceAttributes['aether.criticality'], '') AS aether_criticality
-- FROM otel.otel_logs
-- )
-- WHERE Timestamp > now() - INTERVAL 2 HOUR
--   AND Timestamp < (SELECT metadata_modification_time FROM system.tables WHERE database = 'aether' AND name = 'alert_log_hits_mv');

-- Talos kernel OOM kill lines (log.stream = 'talos-kmsg'). Separate view so
-- alert_log_hits_mv stays unchanged. No backfill: the rule window is 5 minutes,
-- and the rule switches only after this view is live and proven. Uses only
-- non-throwing functions (map lookup, startsWith, position, equality).
CREATE MATERIALIZED VIEW IF NOT EXISTS aether.alert_log_hits_talos_mv
TO aether.alert_log_hits AS
SELECT
    Timestamp,
    'talos_oom_kill' AS Kind,
    ServiceName AS node
FROM otel.otel_logs
WHERE ResourceAttributes['log.stream'] = 'talos-kmsg'
  AND startsWith(Body, '[talos] ')
  AND position(Body, 'runtime.OOMController') > 0
  AND position(Body, 'Sending SIGKILL to cgroup') > 0;

-- Latest talos-kmsg timestamp per node, with no TTL so silent nodes remain
-- visible to talos-kernel-logs-missing. Readers query:
--   SELECT node, max(last_seen) FROM aether.talos_kmsg_last_seen GROUP BY node
CREATE TABLE IF NOT EXISTS aether.talos_kmsg_last_seen (
    node LowCardinality(String),
    last_seen SimpleAggregateFunction(max, DateTime64(9))
)
ENGINE = AggregatingMergeTree
ORDER BY node;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.talos_kmsg_last_seen_mv
TO aether.talos_kmsg_last_seen AS
SELECT
    ServiceName AS node,
    Timestamp AS last_seen
FROM otel.otel_logs
WHERE ResourceAttributes['log.stream'] = 'talos-kmsg';

-- Executable 7-day seed. Safe to re-run because the reader computes
-- max(last_seen). A deploy does not run this file; clickhouse-reconcile.service
-- runs it (and this seed) only when started.
INSERT INTO aether.talos_kmsg_last_seen
SELECT
    ServiceName,
    max(Timestamp)
FROM otel.otel_logs
WHERE startsWith(ServiceName, 'talos-')
  AND Timestamp > now() - INTERVAL 7 DAY
  AND ResourceAttributes['log.stream'] = 'talos-kmsg'
GROUP BY ServiceName;
