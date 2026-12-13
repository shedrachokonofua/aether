"""Offline contract tests for provisioned Grafana dashboard variables."""

import json
import unittest
from pathlib import Path


DASHBOARDS = Path(__file__).resolve().parents[1] / "tofu/k8s-platform/grafana_assets/dashboards"


class DashboardVariables(unittest.TestCase):
    def test_clickhouse_query_variables(self):
        # ClickHouse metricFindQuery accepts a string or a CHQuery with rawSql.
        # SQL in an object named "query" silently yields an empty dropdown.
        for path in DASHBOARDS.glob("*.json"):
            dashboard = json.loads(path.read_text())
            for variable in dashboard.get("templating", {}).get("list", []):
                source = variable.get("datasource") or {}
                if variable["type"] != "query" or not isinstance(source, dict):
                    continue
                if source.get("uid") != "clickhouse":
                    continue
                with self.subTest(dashboard=path.stem, variable=variable["name"]):
                    query = variable["query"]
                    if isinstance(query, dict):
                        self.assertIn(query.get("editorType"), (None, "sql", "builder"))
                        query = query.get("rawSql")
                    self.assertIsInstance(query, str)
                    self.assertTrue(query.strip())

    def test_talos_diagnosis(self):
        dash = json.loads((DASHBOARDS / "talos-kubelet-cpu.json").read_text())
        sql = {p["id"]: p["targets"][0]["rawSql"] for p in dash["panels"] if p.get("targets")}
        # Alert links pin panel 3. Kubelet activity is a different denominator.
        self.assertIn("node_cpu_seconds_total", sql[3])
        self.assertIn("/podruntime/kubelet", sql[10])
        self.assertIn("/kubepods", sql[10])
        self.assertIn("sumOrNullIf", sql[10])
        self.assertNotIn("otel_private.", " ".join(sql.values()))
        self.assertIn("otel.profile_kubelet_paths", sql[14])
        self.assertIn("ORDER BY branch", sql[14])
        self.assertIn("sumIf(ns,depth=length(path))", sql[14])
        self.assertIn("old_mins>=12 AND new_mins>=12", sql[16])
        self.assertIn("node_pressure_cpu_waiting_seconds_total", sql[16])
        for k in [11, 13, 15]:
            self.assertIn("otel.profile_kubelet_cpu", sql[k])

    def test_talos_alert_link_and_panel_selection(self):
        dashboard = json.loads((DASHBOARDS / "talos-kubelet-cpu.json").read_text())
        variables = {v["name"]: v for v in dashboard["templating"]["list"]}
        # Old bookmarks can explicitly supply var-node= with no value.
        self.assertEqual(variables["node"]["hide"], 2)
        target = variables["target"]
        self.assertEqual(target["label"], "Node")
        self.assertTrue(target["refresh"])
        self.assertIn("nullIf(${node:sqlstring}, '')", target["query"]["rawSql"])
        self.assertIn("talos-mouse", target["query"]["rawSql"])
        for panel in dashboard["panels"]:
            for query in panel.get("targets", []):
                with self.subTest(panel=panel["id"]):
                    self.assertIn("${target:sqlstring}", query["rawSql"])
                    self.assertNotIn("${node:sqlstring}", query["rawSql"])


if __name__ == "__main__":
    unittest.main()
