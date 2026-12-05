-- =============================================================================
-- Metatron 3-Tier Purple-Team ClickHouse Grading Queries (L1 / L2 / L3)
-- =============================================================================
-- Executed by Metatron Core after every Warm -> Detonate -> Revert cycle and
-- queried by Grafana (`metatron-ndr-purple.json`) via datasource `clickhouse`.
--
-- Naming conventions match existing Aether ClickHouse tables:
--   - zeek.{conn,dns,ssl,ssh,notice}
--   - suricata.{alert,flow,dns,http,tls}
--   - aether.{router_fw_events,k8s_flows,tailnet_gateway_flows}
--   - otel.otel_logs
--   - metatron.{triage_ledger,purple_team_runs}

-- -----------------------------------------------------------------------------
-- 1. Rollup Scorecard (Last 30 Days) per Simulation & Control Plane
-- -----------------------------------------------------------------------------
SELECT
    simulation_id,
    framework,
    platform,
    mitre_technique,
    count() AS total_runs,
    round(100.0 * countIf(l1_telemetry_pass = 1) / count(), 1) AS l1_telemetry_pct,
    round(100.0 * countIf(l2_detection_pass = 1) / count(), 1) AS l2_detection_pct,
    round(100.0 * countIf(l3_prevention_pass = 1) / count(), 1) AS l3_prevention_pct,
    round(quantileIf(0.5)(mttd_seconds, l2_detection_pass = 1), 1) AS mttd_p50_sec,
    round(quantileIf(0.95)(mttd_seconds, l2_detection_pass = 1), 1) AS mttd_p95_sec,
    countIf(l1_telemetry_pass = 1 AND l2_detection_pass = 0) AS silent_detection_gaps,
    max(detonated_at) AS last_run_at
FROM metatron.purple_team_runs
WHERE detonated_at >= now() - INTERVAL 30 DAY
GROUP BY simulation_id, framework, platform, mitre_technique
ORDER BY silent_detection_gaps DESC, l2_detection_pct ASC, simulation_id ASC;

-- -----------------------------------------------------------------------------
-- 2. Silent Detection Gap Finder (Feeds Cicada Detection-as-Code Auto-MRs)
--    Finds simulations where telemetry landed (L1=1) and revert succeeded, but
--    NO detection fired (L2=0) across the latest 2 consecutive runs.
-- -----------------------------------------------------------------------------
WITH ranked AS (
    SELECT
        simulation_id,
        platform,
        mitre_technique,
        detonated_at,
        l1_telemetry_pass,
        l2_detection_pass,
        l3_prevention_pass,
        revert_pass,
        row_number() OVER (PARTITION BY simulation_id ORDER BY detonated_at DESC) AS rn
    FROM metatron.purple_team_runs
    WHERE detonated_at >= now() - INTERVAL 14 DAY
)
SELECT
    simulation_id,
    any(platform) AS platform,
    any(mitre_technique) AS mitre_technique,
    count() AS recent_runs,
    sum(l1_telemetry_pass) AS l1_passes,
    sum(l2_detection_pass) AS l2_passes,
    max(detonated_at) AS latest_detonation
FROM ranked
WHERE rn <= 2
GROUP BY simulation_id
HAVING l1_passes = 2 AND l2_passes = 0;

-- -----------------------------------------------------------------------------
-- 3. Sensor Ingestion Lag Check (L1 Telemetry Health SLA)
-- -----------------------------------------------------------------------------
SELECT
    platform,
    simulation_id,
    round(avg(l1_ingest_lag_seconds), 2) AS avg_ingest_lag_sec,
    round(max(l1_ingest_lag_seconds), 2) AS max_ingest_lag_sec,
    countIf(l1_telemetry_pass = 0) AS missed_telemetry_runs
FROM metatron.purple_team_runs
WHERE detonated_at >= now() - INTERVAL 7 DAY
GROUP BY platform, simulation_id
ORDER BY missed_telemetry_runs DESC, max_ingest_lag_sec DESC;

-- -----------------------------------------------------------------------------
-- 4. Prevention Regression Check (L3 Enforcement Block Failures)
-- -----------------------------------------------------------------------------
SELECT
    detonated_at,
    run_id,
    simulation_id,
    platform,
    enforcement_control,
    l3_expected_outcome,
    l3_actual_outcome
FROM metatron.purple_team_runs
WHERE detonated_at >= now() - INTERVAL 7 DAY
  AND l3_prevention_applicable = 1
  AND l3_prevention_pass = 0
ORDER BY detonated_at DESC
LIMIT 50;
