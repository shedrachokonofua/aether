-- Least-privilege ClickHouse diagnostic views over system.{query_log,text_log,error_log}.
-- Exposes normalized query telemetry (literals scrubbed via normalizeQuery),
-- warning/error server logs (clickhouse-server.err.log equivalent), and error
-- code counters under otel.* via SQL SECURITY DEFINER so staff/agent readers
-- (grafana_readonly, hyperdx_reader, staff_reader_role, agent_reader) can
-- diagnose ClickHouse slowness, OOMs, and query failures without ever granting
-- direct SELECT on system.* or exposing literal query values/secrets.
-- Tenant roles only receive explicit grants on otelTables and cannot read views.
CREATE DATABASE IF NOT EXISTS otel;

SYSTEM FLUSH LOGS;

CREATE OR REPLACE VIEW otel.clickhouse_query_summary
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    event_date,
    event_time,
    type,
    user,
    query_kind,
    normalized_query_hash,
    left(normalizeQuery(query), 500) AS normalized_query,
    databases,
    tables,
    query_duration_ms,
    read_rows,
    read_bytes,
    written_rows,
    written_bytes,
    result_rows,
    memory_usage,
    exception_code,
    left(exception, 500) AS exception,
    query_id,
    interface,
    client_name
FROM system.query_log
WHERE type IN ('QueryFinish', 'ExceptionBeforeStart', 'ExceptionWhileProcessing');

CREATE OR REPLACE VIEW otel.clickhouse_server_errors
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    event_date,
    event_time,
    level,
    logger_name,
    left(message, 1000) AS message,
    query_id,
    thread_name
FROM system.text_log
WHERE level <= 'Warning';

CREATE OR REPLACE VIEW otel.clickhouse_error_counts
DEFINER = aether
SQL SECURITY DEFINER
AS
SELECT
    event_date,
    event_time,
    code,
    errorCodeToName(code) AS name,
    value,
    remote,
    last_error_time,
    left(last_error_message, 500) AS last_error_message
FROM system.error_log;
