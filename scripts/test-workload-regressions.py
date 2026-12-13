"""Exercise the actual CPU triage SQL against disposable offline ClickHouse tables."""

import json
from pathlib import Path
import subprocess
import unittest


IMAGE = "clickhouse/clickhouse-server@sha256:b183a9a48a572846da889d789c63645de57a3ee78b3bc2df72c723a42e2d3227"
ASSETS = Path(__file__).resolve().parents[1] / "tofu/k8s-platform/grafana_assets"
QUERY = (ASSETS / "sql/workload-regressions.sql").read_text()
FIXTURE = """
CREATE DATABASE otel;
CREATE TABLE otel.profile_cpu_by_workload
(node String, bucket DateTime, k8s_namespace String, workload String,
 estimated_cpu_seconds Float64, sample_count UInt64, sample_source String) ENGINE=Memory;
CREATE TABLE otel.otel_metrics_sum
(TimeUnix DateTime, ServiceName String, MetricName String, Attributes Map(String,String), Value Float64) ENGINE=Memory;
CREATE DATABASE aether;
CREATE TABLE aether.alert_metrics_gauge
(ServiceName String, MetricName String, ResourceAttributes Map(String,String),
 Attributes Map(String,String), TimeUnix DateTime, Value Float64) ENGINE=Memory;

-- The test clock ends at 01:00 after ingestion grace. Minute 0 is the start of the baseline.
INSERT INTO otel.profile_cpu_by_workload
SELECT host, toDateTime('2026-01-01 00:35:00') + toIntervalMinute(number),
       if(job='host','','test'), job,
       multiIf(number>=25,100,number<15,6,job='burst' AND number>=20,6,job='flat',6,18),
       if(job='too_few',1,100), if(job='snapshot','pprof','ebpf')
FROM numbers(27)
ARRAY JOIN ['talos-ok','talos-gap','talos-no-psi'] AS host
CROSS JOIN (SELECT arrayJoin(['host','known','burst','flat','new','sparse','too_few','snapshot']) AS job) AS jobs
WHERE NOT (host='talos-gap' AND number IN (16,17))
  AND (job!='new' OR number>=15)
  AND (job!='sparse' OR number>=14);

-- A counter reset must not suppress the other 18 valid half-minute intervals.
INSERT INTO otel.otel_metrics_sum
SELECT toDateTime('2026-01-01 00:50:00') + toIntervalSecond(30*number),
       'node-exporter', 'node_pressure_cpu_waiting_seconds_total',
       map('node','talos-ok'), (number % 10)*3 FROM numbers(20);
INSERT INTO otel.otel_metrics_sum VALUES
('2026-01-01 00:51:00','node-exporter','node_cpu_seconds_total',map('node','talos-missing'),10);
"""


class Triage(unittest.TestCase):
    def test_windows_and_missing_data(self):
        rows = run_sql(FIXTURE, QUERY)
        eligible = [r for r in rows if r["workload"]]
        self.assertEqual(len(eligible), 6)
        self.assertEqual({r["node"] for r in eligible}, {"talos-ok", "talos-no-psi"})
        for r in eligible:
            expected = {"new": "newly_observed", "sparse": "insufficient_baseline",
                        "known": "known_baseline"}[r["workload"]]
            self.assertEqual(r["baseline_status"], expected)
            self.assertEqual(r["node_cpu_wait_pct"], 10 if r["node"] == "talos-ok" else None)
            self.assertEqual(r["w1_mcpu"], 300)
            self.assertEqual(r["w2_mcpu"], 300)
            if r["workload"] == "known":
                self.assertEqual(r["delta_w2_mcpu"], 200)
        self.assertEqual({r["node"] for r in rows if not r["covered"]}, {"talos-gap", "talos-missing"})


ALERT = subprocess.check_output(
    ["yq", "-r", ".groups[0].rules[0].data[0].model.rawSql", ASSETS / "alerting/rules/workload-cpu.yml"],
    text=True,
)
COVERAGE_ALERT = subprocess.check_output(
    ["yq", "-r", ".groups[0].rules[1].data[0].model.rawSql", ASSETS / "alerting/rules/workload-cpu.yml"],
    text=True,
)
SCHEMA = FIXTURE.split("-- The test clock")[0]
# Extra talos-ok workloads; mcpu = seconds per minute * 1000 / 60. Baseline is 100m.
ALERT_FIXTURE = FIXTURE + """
INSERT INTO otel.profile_cpu_by_workload
SELECT 'talos-ok', toDateTime('2026-01-01 00:35:00') + toIntervalMinute(number),
       'test', spec.1, multiIf(number<15, 6.0, number<20, spec.2, spec.3), 100, 'ebpf'
FROM numbers(25)
ARRAY JOIN [('edge100',12.0,12.0),('edge99',11.94,11.94),
            ('w2low',15.0,11.94),('lower',15.0,12.0)] AS spec;
-- Covered node with only 5% CPU PSI wait.
INSERT INTO otel.profile_cpu_by_workload
SELECT 'talos-low-psi', toDateTime('2026-01-01 00:35:00') + toIntervalMinute(number),
       if(job='host','','test'), job, if(number<15, 6.0, 18.0), 100, 'ebpf'
FROM numbers(25) AS ticks CROSS JOIN (SELECT arrayJoin(['host','known']) AS job) AS jobs;
INSERT INTO otel.otel_metrics_sum
SELECT toDateTime('2026-01-01 00:50:00') + toIntervalSecond(30*number),
       'node-exporter', 'node_pressure_cpu_waiting_seconds_total',
       map('node','talos-low-psi'), number*1.5 FROM numbers(20);
"""


def run_sql(fixture, sql):
    sql = sql.replace("now()", "toDateTime('2026-01-01 01:02:00')").strip().rstrip(";")
    run = subprocess.run(
        ["docker", "run", "--rm", "-i", "--pull=never", "--network=none",
         "--entrypoint", "clickhouse", IMAGE, "local", "--multiquery"],
        input=fixture + sql + " FORMAT JSONEachRow;", text=True, capture_output=True,
        timeout=45,
    )
    assert run.returncode == 0, run.stderr[:600]
    return [json.loads(line) for line in run.stdout.splitlines()]


class Alert(unittest.TestCase):
    def wrapped(self):
        self.assertEqual(ALERT.count("__FLEET_SQL__"), 1)
        return ALERT.replace("__FLEET_SQL__", QUERY.strip().rstrip(";"))

    def test_alert_rows(self):
        rows = run_sql(ALERT_FIXTURE, self.wrapped())
        # Excluded: new, sparse, burst, flat, too_few, snapshot, host rows, edge99,
        # w2low (min 99), uncovered talos-gap, no-PSI node and 5% PSI node.
        self.assertEqual(rows, [
            {"node": "talos-ok", "namespace": "test", "workload": "known", "value": 200},
            {"node": "talos-ok", "namespace": "test", "workload": "edge100", "value": 100},
            {"node": "talos-ok", "namespace": "test", "workload": "lower", "value": 100},
        ])

    def test_no_data_is_healthy(self):
        self.assertEqual(run_sql(SCHEMA, self.wrapped()), [])


class CoverageAlert(unittest.TestCase):
    def wrapped(self):
        self.assertEqual(COVERAGE_ALERT.count("__FLEET_SQL__"), 1)
        return COVERAGE_ALERT.replace("__FLEET_SQL__", QUERY.strip().rstrip(";"))

    def test_coverage_alert_detects_missing_nodes(self):
        rows = run_sql(FIXTURE, self.wrapped())
        self.assertEqual(rows, [
            {"node": "talos-missing", "value": 25},
            {"node": "talos-gap", "value": 2},
            {"node": "talos-no-psi", "value": 0},
            {"node": "talos-ok", "value": 0},
        ])

    def test_no_data_returns_empty_for_alerting_nodata(self):
        # Rule sets noDataState: Alerting so empty output triggers an alert when telemetry vanishes.
        self.assertEqual(run_sql(SCHEMA, self.wrapped()), [])

    def nix_builder_fixture(self, instances, running):
        return FIXTURE + f"""
INSERT INTO otel.profile_cpu_by_workload
SELECT 'nix-builder', toDateTime('2026-01-01 00:35:00') + toIntervalMinute(number),
       '', '', 6.0, 100, 'ebpf'
FROM numbers(10);
INSERT INTO aether.alert_metrics_gauge
SELECT 'proxmox-cluster', 'pve_up',
       map('service.instance.id', concat('192.168.2.', toString(number + 201))),
       map('id', 'qemu/1033'), toDateTime('2026-01-01 00:50:00'),
       if(number = 0 AND {int(running)} = 1, 1, 0)
FROM numbers({instances});
"""

    def test_stopped_nix_builder_is_suppressed(self):
        rows = run_sql(self.nix_builder_fixture(5, False), self.wrapped())
        self.assertFalse(any(r['node'] == 'nix-builder' for r in rows))
        self.assertEqual(rows, [
            {"node": "talos-missing", "value": 25},
            {"node": "talos-gap", "value": 2},
            {"node": "talos-no-psi", "value": 0},
            {"node": "talos-ok", "value": 0},
        ])

    def test_running_nix_builder_still_alerts(self):
        rows = run_sql(self.nix_builder_fixture(5, True), self.wrapped())
        self.assertTrue(any(r['node'] == 'nix-builder' and r['value'] > 0 for r in rows))

    def test_two_instance_stop_is_not_enough(self):
        rows = run_sql(self.nix_builder_fixture(2, False), self.wrapped())
        self.assertTrue(any(r['node'] == 'nix-builder' and r['value'] > 0 for r in rows))


if __name__ == "__main__":
    unittest.main()
