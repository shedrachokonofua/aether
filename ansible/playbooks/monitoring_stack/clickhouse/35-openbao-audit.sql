-- OpenBao audit lines in typed columns, kept at insert time, for the four
-- audit rules in tofu/home/kubernetes/grafana/alerting/rules/openbao.yml
-- (root token created, policy changed, auth method changed, audit silent).
--
-- Each of those rules parsed the JSON Body of every audit line of the last
-- 15 minutes in otel.otel_logs (~50 MB per evaluation, four rules). This
-- table holds one row per audit line (all of them: the silent rule counts
-- rows) with exactly the fields the rules test, extracted with the rules'
-- own JSONExtract expressions. Non-throwing functions only: a failing view
-- would fail the otel_logs insert.
CREATE TABLE IF NOT EXISTS otel.openbao_audit (
    Timestamp DateTime64(9) CODEC(Delta(8), ZSTD(1)),
    type LowCardinality(String),
    error String,
    operation LowCardinality(String),
    path String,
    policies Array(String),
    token_policies Array(String)
)
ENGINE = MergeTree
PARTITION BY toDate(Timestamp)
ORDER BY Timestamp
TTL toDateTime(Timestamp) + INTERVAL 30 DAY
SETTINGS ttl_only_drop_parts = 1;

CREATE MATERIALIZED VIEW IF NOT EXISTS otel.openbao_audit_mv
TO otel.openbao_audit AS
SELECT
    Timestamp,
    JSONExtractString(Body, 'type') AS type,
    JSONExtractString(Body, 'error') AS error,
    JSONExtractString(Body, 'request', 'operation') AS operation,
    JSONExtractString(Body, 'request', 'path') AS path,
    JSONExtract(Body, 'response', 'auth', 'policies', 'Array(String)') AS policies,
    JSONExtract(Body, 'response', 'auth', 'token_policies', 'Array(String)') AS token_policies
FROM otel.otel_logs
WHERE ResourceAttributes['log.source'] = 'openbao-audit';
