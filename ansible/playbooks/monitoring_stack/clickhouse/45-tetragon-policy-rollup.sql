-- 1-minute Tetragon policy hit rollup for Metatron telemetry pulse (`tetragon_24h`).
--
-- `otel.otel_logs` stores ~1.5 GB/hr (~33 GB/24h) of 4 KB Tetragon JSON payloads
-- under `ServiceName = 'tetragon'`, and `idx_lower_body` (`tokenbf_v1 GRANULARITY 8`)
-- cannot prune hyphenated policy names across 65k-row blocks. Evaluating the two
-- policy groups once at insert time stores ~60 tiny rows/hr (~15 KB/day) and cuts
-- Metatron's 60/hr `tetragon_24h` scan from ~30 GB/q (~1,800 GB/hr) to <50 KB/q.
--
-- Independent UInt64 counters guarantee exact parity with the two `countIf(...)`
-- expressions even if a single log line ever matches both groups.
CREATE DATABASE IF NOT EXISTS aether;

CREATE TABLE IF NOT EXISTS aether.tetragon_policy_minute (
    bucket DateTime,
    escape_hits UInt64,
    untrusted_hits UInt64
)
ENGINE = SummingMergeTree
PARTITION BY toDate(bucket)
ORDER BY bucket
TTL bucket + INTERVAL 30 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS aether.tetragon_policy_minute_mv
TO aether.tetragon_policy_minute AS
SELECT
    toStartOfMinute(Timestamp) AS bucket,
    sum(toUInt64(
        position(Body, 'tetragon-privilege-escalation') > 0
        OR position(Body, 'tetragon-mount-namespace') > 0
        OR position(Body, 'tetragon-host-runtime-socket') > 0
        OR position(Body, 'tetragon-kernel-module') > 0
    )) AS escape_hits,
    sum(toUInt64(
        position(Body, 'tetragon-sensitive-file-access') > 0
        OR position(Body, 'tetragon-unprivileged-userns') > 0
    )) AS untrusted_hits
FROM otel.otel_logs
WHERE ServiceName = 'tetragon'
  AND (
    position(Body, 'tetragon-privilege-escalation') > 0
    OR position(Body, 'tetragon-mount-namespace') > 0
    OR position(Body, 'tetragon-host-runtime-socket') > 0
    OR position(Body, 'tetragon-kernel-module') > 0
    OR position(Body, 'tetragon-sensitive-file-access') > 0
    OR position(Body, 'tetragon-unprivileged-userns') > 0
  )
GROUP BY bucket;
