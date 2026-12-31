-- rawSql of otel-profiler-memory-refusals at commit 855b06c0793b2d92c652a3ed248a410ac037c13d.
-- The check runs it as the false success control: it must not see a profile loss.
WITH direct_refusals AS (
  SELECT
    coalesce(nullIf(Attributes['node'], ''), nullIf(ResourceAttributes['k8s.node.name'], ''), 'unknown') AS node,
    sum(delta) AS refused
  FROM (
    SELECT
      Attributes,
      ResourceAttributes,
      StartTimeUnix,
      arraySum(arrayMap((d, x) -> if(d < 0, x, d),
        arrayDifference(arrayMap(p -> p.2, arraySort(groupArray((TimeUnix, Value))))),
        arrayMap(p -> p.2, arraySort(groupArray((TimeUnix, Value)))))) AS delta
    FROM otel.otel_metrics_sum
    WHERE (ServiceName = 'otel-profiler' OR Attributes['exported_job'] = 'otel-profiler')
      AND MetricName IN (
        'otelcol_processor_refused_profile_samples',
        'otelcol_processor_memory_limiter_refused_profile_samples',
        'otelcol_processor_refused_metric_points',
        'otelcol_processor_refused_log_records',
        'otelcol_processor_refused_spans',
        'otelcol_receiver_refused_profile_samples',
        'otelcol_exporter_send_failed_profile_samples'
      )
      AND TimeUnix > now() - INTERVAL 300 SECOND
    GROUP BY ServiceName, MetricName, ResourceAttributes['service.instance.id'], Attributes, ResourceAttributes, StartTimeUnix
  )
  GROUP BY node
),
mem_limiter_gap AS (
  SELECT
    coalesce(nullIf(Attributes['node'], ''), nullIf(ResourceAttributes['k8s.node.name'], ''), 'unknown') AS node,
    greatest(0, sumIf(delta, MetricName = 'otelcol_processor_incoming_items') - sumIf(delta, MetricName = 'otelcol_processor_outgoing_items')) AS dropped
  FROM (
    SELECT
      MetricName,
      Attributes,
      ResourceAttributes,
      StartTimeUnix,
      arraySum(arrayMap((d, x) -> if(d < 0, x, d),
        arrayDifference(arrayMap(p -> p.2, arraySort(groupArray((TimeUnix, Value))))),
        arrayMap(p -> p.2, arraySort(groupArray((TimeUnix, Value)))))) AS delta
    FROM otel.otel_metrics_sum
    WHERE (ServiceName = 'otel-profiler' OR Attributes['exported_job'] = 'otel-profiler')
      AND MetricName IN ('otelcol_processor_incoming_items', 'otelcol_processor_outgoing_items')
      AND Attributes['processor'] = 'memory_limiter'
      AND TimeUnix > now() - INTERVAL 300 SECOND
    GROUP BY ServiceName, MetricName, ResourceAttributes['service.instance.id'], Attributes, ResourceAttributes, StartTimeUnix
  )
  GROUP BY node
)
SELECT node, toFloat64(sum(val)) AS value
FROM (
  SELECT node, refused AS val FROM direct_refusals
  UNION ALL
  SELECT node, dropped AS val FROM mem_limiter_gap
)
GROUP BY node
HAVING value > 0
