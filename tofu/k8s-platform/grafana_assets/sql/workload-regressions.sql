-- Advisory CPU triage over namespaced eBPF samples. Compare two five-minute
-- intervals against the prior 15 minutes. Allow two minutes for ingestion.
-- Divide by covered node minutes, including minutes with no workload samples.
-- New or sparse observations are leads, not confirmed regressions.
WITH
    toStartOfMinute(now() - INTERVAL 2 MINUTE) AS stop,      -- ingestion grace: 2 min
    stop - INTERVAL 10 MINUTE AS w1_start,
    stop - INTERVAL 5 MINUTE AS w2_start,
    stop - INTERVAL 25 MINUTE AS base_start,
    -- thresholds
    12 AS min_base_node_min,     -- of 15 baseline minutes the node must report
    4 AS min_win_node_min,       -- of 5 minutes per recent window the node must report
    20 AS min_samples,           -- eBPF samples per window (and baseline for "known")
    3 AS min_base_wl_min,        -- minutes workload seen in baseline to be "known"
    50 AS min_delta_mcpu,        -- material absolute increase, each window
    1.5 AS min_ratio,            -- each window >= ratio x baseline (known baseline only)
    10 AS min_cpu_wait_pct,      -- absolute floor (%) for node CPU wait gate
    2 AS min_cpu_wait_ratio,     -- current wait must reach this multiple of node baseline
    72 AS min_wait_base_buckets, -- 12 hours of valid 10-minute baseline buckets
    24 AS wait_base_hours,       -- baseline look-back window in hours
    w1_start - toIntervalHour(wait_base_hours) AS wait_base_start,
    minutes AS (
        SELECT node, bucket, k8s_namespace AS ns, workload,
            sum(estimated_cpu_seconds) AS cpu, sum(sample_count) AS n
        FROM otel.profile_cpu_by_workload
        WHERE sample_source = 'ebpf' AND bucket >= base_start AND bucket < stop
        GROUP BY node, bucket, ns, workload
    ),
    node_cov AS (   -- node-level coverage counts host/unattributed rows too
        SELECT node,
            uniqExactIf(bucket, bucket < w1_start) AS b_min,
            uniqExactIf(bucket, bucket >= w1_start AND bucket < w2_start) AS w1_min,
            uniqExactIf(bucket, bucket >= w2_start) AS w2_min
        FROM minutes
        GROUP BY node
    ),
    fleet AS (
        SELECT node FROM node_cov
        UNION DISTINCT
        SELECT Attributes['node'] AS node
        FROM otel.otel_metrics_sum
        WHERE ServiceName = 'node-exporter' AND MetricName = 'node_cpu_seconds_total'
          AND TimeUnix >= base_start AND TimeUnix < stop AND startsWith(node, 'talos-')
    ),
    wl AS (
        SELECT node, ns, workload,
            sumIf(cpu, bucket < w1_start) AS b_cpu,
            sumIf(n, bucket < w1_start) AS b_n,
            uniqExactIf(bucket, bucket < w1_start) AS b_wl_min,
            sumIf(cpu, bucket >= w1_start AND bucket < w2_start) AS w1_cpu,
            sumIf(n, bucket >= w1_start AND bucket < w2_start) AS w1_n,
            sumIf(cpu, bucket >= w2_start) AS w2_cpu,
            sumIf(n, bucket >= w2_start) AS w2_n
        FROM minutes
        WHERE ns != '' AND workload != ''
        GROUP BY node, ns, workload
    ),
    scored AS (
        SELECT wl.node AS node, ns, workload, b_n, w1_n, w2_n, b_wl_min,
            b_min, w1_min, w2_min,
            1000 * b_cpu / nullIf(60 * b_min, 0) AS b_m,
            1000 * w1_cpu / nullIf(60 * w1_min, 0) AS w1_m,
            1000 * w2_cpu / nullIf(60 * w2_min, 0) AS w2_m,
            w1_m - b_m AS d1,
            w2_m - b_m AS d2,
            multiIf(b_n = 0, 'newly_observed',
                b_n >= min_samples AND b_wl_min >= min_base_wl_min, 'known_baseline',
                'insufficient_baseline') AS baseline_status
        FROM wl INNER JOIN node_cov ON wl.node = node_cov.node
        WHERE b_min >= min_base_node_min AND w1_min >= min_win_node_min AND w2_min >= min_win_node_min
    ),
    psi_pairs AS (  -- node PSI counter, last 10 min; consecutive-point increments
        SELECT Attributes['node'] AS host, TimeUnix AS t, Value AS v,
            lagInFrame(Value, 1) OVER w AS pv,
            lagInFrame(TimeUnix, 1) OVER w AS pt
        FROM otel.otel_metrics_sum
        WHERE ServiceName = 'node-exporter'
            AND MetricName = 'node_pressure_cpu_waiting_seconds_total'
            AND TimeUnix >= w1_start - INTERVAL 3 MINUTE AND TimeUnix < stop
        WINDOW w AS (PARTITION BY Attributes['node'] ORDER BY TimeUnix
                     ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)
    ),
    pressure AS (   -- drop intervals with counter reset (v < pv), gaps >180s or no prior point
        SELECT host,
            round(100 * sumIf(v - pv, ok) / nullIf(sumIf(dt, ok), 0), 1) AS wait_pct
        FROM (
            SELECT host, v, pv,
                dateDiff('second', pt, t) AS dt,
                pt >= w1_start AND v >= pv AND dt > 0 AND dt <= 180 AS ok
            FROM psi_pairs
        )
        GROUP BY host
        HAVING sumIf(dt, ok) >= 480      -- >=80% of the 10 min validly observed
    ),
    pressure_baseline AS (  -- node PSI baseline: median of valid 10-min buckets in [wait_base_start, w1_start)
        SELECT host,
            toNullable(round(quantileExact(0.5)(bucket_wait), 1)) AS node_cpu_wait_baseline_pct
        FROM (
            SELECT host,
                toStartOfInterval(t, INTERVAL 10 MINUTE) AS bucket,
                100 * sum(v - pv) / sum(dt) AS bucket_wait
            FROM (
                SELECT host, t, v, pv,
                    dateDiff('second', pt, t) AS dt
                FROM (
                    SELECT Attributes['node'] AS host, TimeUnix AS t, Value AS v,
                        lagInFrame(Value, 1) OVER w AS pv,
                        lagInFrame(TimeUnix, 1) OVER w AS pt
                    FROM otel.otel_metrics_sum
                    WHERE ServiceName = 'node-exporter'
                        AND MetricName = 'node_pressure_cpu_waiting_seconds_total'
                        AND TimeUnix >= wait_base_start AND TimeUnix < w1_start
                    WINDOW w AS (PARTITION BY Attributes['node'] ORDER BY TimeUnix
                                 ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)
                )
                WHERE pt >= wait_base_start
            )
            WHERE v >= pv AND dt > 0 AND dt <= 180
            GROUP BY host, bucket
            HAVING sum(dt) >= 480      -- >=80% of the 10 min validly observed
        )
        GROUP BY host
        HAVING count() >= min_wait_base_buckets
    ),
    candidates AS (
        SELECT
            row_number() OVER (ORDER BY baseline_status = 'known_baseline' DESC, least(d1, d2) DESC, node, ns, workload) AS rank,
            ns AS namespace,
            workload,
            node,
            baseline_status,
            round(b_m, 1) AS baseline_mcpu,
            round(w1_m, 1) AS w1_mcpu,
            round(w2_m, 1) AS w2_mcpu,
            round(d1, 1) AS delta_w1_mcpu,
            round(d2, 1) AS delta_w2_mcpu,
            concat(toString(b_n), '/', toString(w1_n), '/', toString(w2_n)) AS samples_base_w1_w2
        FROM scored
        WHERE d1 >= min_delta_mcpu AND d2 >= min_delta_mcpu
            AND w1_n >= min_samples AND w2_n >= min_samples
            AND (baseline_status != 'known_baseline'
                 OR (w1_m >= min_ratio * b_m AND w2_m >= min_ratio * b_m))
        ORDER BY rank
        LIMIT 100
    )
-- Return coverage even when no candidate qualified. Include nodes observed by
-- node-exporter but absent from the profile stream. Missing pressure or baseline
-- stays NULL; the gate falls back to the absolute floor.
SELECT toString(stop, 'UTC') AS end_utc, fleet.node AS node,
    ifNull(b_min,0) AS baseline_minutes, ifNull(w1_min,0) AS first_minutes, ifNull(w2_min,0) AS second_minutes,
    baseline_minutes >= min_base_node_min AND first_minutes >= min_win_node_min
        AND second_minutes >= min_win_node_min AS covered,
    candidates.rank AS position, candidates.namespace AS namespace,
    candidates.workload AS workload, baseline_status,
    baseline_mcpu, w1_mcpu, w2_mcpu, delta_w1_mcpu, delta_w2_mcpu, samples_base_w1_w2,
    pressure.wait_pct AS node_cpu_wait_pct,
    pressure_baseline.node_cpu_wait_baseline_pct AS node_cpu_wait_baseline_pct,
    toFloat64(greatest(min_cpu_wait_pct, min_cpu_wait_ratio * ifNull(node_cpu_wait_baseline_pct, 0))) AS node_cpu_wait_threshold_pct
FROM fleet
LEFT JOIN node_cov ON fleet.node = node_cov.node
LEFT JOIN candidates ON fleet.node = candidates.node
LEFT JOIN pressure ON fleet.node = pressure.host
LEFT JOIN pressure_baseline ON fleet.node = pressure_baseline.host
ORDER BY ifNull(position,0)=0, position, node;
