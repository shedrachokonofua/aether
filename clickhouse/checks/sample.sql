-- All reads are bounded. Never send a raw event or an HTTP field to Yuba.
SELECT throwIf(count() != 6, 'unexpected alert column types')
FROM system.columns
WHERE database = 'suricata' AND table = 'alert' AND (name, type) IN (
    ('tx_id', 'Nullable(UInt64)'), ('tx_guessed', 'Bool'), ('http_url', 'String'),
    ('http_hostname', 'String'), ('http_http_method', 'LowCardinality(String)'), ('xff', 'String')
);

-- ClickHouse may inline SQL UDFs into create_table_query.
SELECT throwIf(count() != 3, 'ingestion view no longer matches the migration')
FROM system.tables
WHERE engine = 'MaterializedView' AND (
    (database = 'suricata' AND name = 'alert_mv'
        AND (position(create_table_query, 'mask_http_target') > 0 OR position(create_table_query, '<redacted>') > 0)
        AND position(create_table_query, 'xff') > 0
        AND position(create_table_query, 'tx_guessed') > 0)
    OR (database = 'suricata' AND name = 'http_mv'
        AND (position(create_table_query, 'mask_http_target') > 0 OR position(create_table_query, '<redacted>') > 0))
    OR (database = 'zeek' AND name = 'ssh_mv'
        AND position(create_table_query, '^ssh') > 0)
);

-- Verify the tailnet attribution view definition without scanning event tables
-- past the helper's bounded row limit.
SELECT throwIf(count() != 1, 'tailnet attribution view no longer matches the migration')
FROM system.tables
WHERE engine = 'View'
  AND database = 'aether'
  AND name = 'tailnet_attributed_conn'
  AND position(create_table_query, 'replaceRegexpOne(toString(z.id_resp_h), ''^::ffff:'', '''')') > 0
  AND position(create_table_query, 'replaceRegexpOne(toString(z.id_orig_h), ''^::ffff:'', '''') = ''10.0.2.2''') > 0;

SELECT throwIf(mask_http_target('GET', 'HTTP/1.1', '/test?token=fixture') != '/test?token=<redacted>'
    OR mask_http_target('', '', '/unknown') != '<nonstandard>', 'HTTP masking failed');

-- A historical row predating an updated projection cannot prove fresh ingest.
-- Goose records timestamps to whole seconds. Wait for an event at least one
-- full clock boundary past the corresponding migration, excluding future rows.
-- Read the newest matching row via the leading Timestamp primary key.
SELECT throwIf(uniqExact(tuple(tx_id, tx_guessed, http_url, http_hostname, http_http_method, xff, community_id)) != 1,
    'no post-migration Suricata alert sample')
FROM (
    SELECT tx_id, tx_guessed, http_url, http_hostname, http_http_method, xff, community_id
    FROM suricata.alert
    WHERE Timestamp >= (SELECT tstamp + INTERVAL 1 SECOND FROM default.yuba_goose_version WHERE version_id = 49 AND is_applied = 1)
      AND Timestamp <= now64(9)
    ORDER BY Timestamp DESC LIMIT 1
);

SELECT throwIf(uniqExact(tuple(http_url, http_hostname, http_http_method)) != 1, 'no post-migration Suricata HTTP sample')
FROM (
    SELECT http_url, http_hostname, http_http_method
    FROM suricata.http
    WHERE Timestamp >= (SELECT tstamp + INTERVAL 1 SECOND FROM default.yuba_goose_version WHERE version_id = 50 AND is_applied = 1)
      AND Timestamp <= now64(9)
    ORDER BY Timestamp DESC LIMIT 1
);

SELECT throwIf(uniqExact(tuple(uid, hassh_server, community_id)) != 1, 'no post-migration Zeek SSH sample')
FROM (
    SELECT uid, hassh_server, community_id
    FROM zeek.ssh
    WHERE Timestamp >= (SELECT tstamp + INTERVAL 1 SECOND FROM default.yuba_goose_version WHERE version_id = 51 AND is_applied = 1)
      AND Timestamp <= now64(9)
    ORDER BY Timestamp DESC LIMIT 1
);

SELECT throwIf(count() != 6, 'unexpected Vigil arrival column types')
FROM system.columns
WHERE database = 'aether' AND table = 'vigil_audit_arrivals' AND (name, type, default_expression) IN (
    ('Timestamp', 'DateTime64(9)', ''), ('ArrivedAt', 'DateTime64(3)', 'now64(3)'),
    ('Provider', 'LowCardinality(String)', ''), ('Collector', 'LowCardinality(String)', ''),
    ('EventId', 'String', ''), ('Body', 'String', '')
);

SELECT throwIf(count() != 2, 'Vigil arrival table, TTL or view no longer matches the migration')
FROM system.tables
WHERE database = 'aether' AND (
    (name = 'vigil_audit_arrivals' AND engine = 'MergeTree'
        AND partition_key = 'toDate(ArrivedAt)'
        AND sorting_key = 'Provider, ArrivedAt, Collector, EventId'
        AND position(create_table_query, 'TTL toDateTime(ArrivedAt) + toIntervalDay(7)') > 0
        AND position(create_table_query, 'ttl_only_drop_parts = 1') > 0)
    OR (name = 'vigil_audit_arrivals_mv' AND engine = 'MaterializedView'
        AND position(create_table_query, 'TO aether.vigil_audit_arrivals') > 0
        AND position(create_table_query, 'FROM otel.otel_logs') > 0
        AND position(create_table_query, 'vigil_summary') > 0)
);

-- The table has no backfill, but require an arrival past the migration's clock
-- second all the same. Look back one hour at most: ClickHouse counts every
-- granule the key range selects against max_rows_to_read, even with LIMIT 1,
-- so an open-ended range would start to fail as arrivals accumulate.
SELECT throwIf(count() != 1, 'no post-migration Vigil audit arrival sample')
FROM (
    SELECT EventId
    FROM aether.vigil_audit_arrivals
    WHERE Provider IN ('aws', 'gcp', 'oci')
      AND ArrivedAt >= greatest(
          (SELECT tstamp + INTERVAL 1 SECOND FROM default.yuba_goose_version WHERE version_id = 53 AND is_applied = 1),
          now() - INTERVAL 1 HOUR)
      AND ArrivedAt <= now64(3)
    LIMIT 1
);
