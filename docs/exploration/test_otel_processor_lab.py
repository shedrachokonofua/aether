"""Offline tests for lab scoring using synthetic spans. No Docker needed."""
import importlib.util
from pathlib import Path
import unittest

SPEC = importlib.util.spec_from_file_location(
    "otel_processor_lab", Path(__file__).with_name("otel-processor-lab.py"))
lab = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(lab)


def span(tid, key, value):
    return {"traceId": tid, "attributes": [{"key": key, "value": value}]}


def forest(tid, flag):
    return span(tid, "anomaly.is_anomaly", {"boolValue": flag})


def rolling(tid, cat):
    return span(tid, "latency.category", {"stringValue": cat})


class ScoreTest(unittest.TestCase):
    def test_scores(self):
        f = [forest("r1", False), forest("r2", True), forest("r3", False), forest("r4", False),
             forest("s", True), forest("e1", True), forest("e2", False)]
        r = [rolling("r1", "normal"), rolling("r2", "normal"), rolling("r3", "slow"),
             rolling("r4", "normal"), rolling("s", "very_slow"), rolling("e1", "normal"),
             rolling("e2", "normal")]
        out = lab.score_detectors(f, r, {"s"}, {"e1", "e2"})
        self.assertEqual(out["isolation_forest"], {
            "regular_spans": 4, "false_positives": 1, "false_positive_rate": 0.25,
            "stall_recall": 1.0, "error_recall": 0.5})
        self.assertEqual(out["rolling_span_latency"]["false_positives"], 1)
        self.assertEqual(out["rolling_span_latency"]["stall_recall"], 1.0)
        self.assertEqual(out["rolling_span_latency"]["error_recall"], 0.0)

    def test_empty_groups_and_untagged(self):
        out = lab.score_detectors([span("r", "x", {"intValue": 1})], [], {"s"}, {"e"})
        self.assertEqual(out["isolation_forest"]["false_positives"], 0)
        self.assertIsNone(out["isolation_forest"]["stall_recall"])
        self.assertIsNone(out["rolling_span_latency"]["false_positive_rate"])

    def test_string_flag(self):
        out = lab.score_detectors([span("s", "anomaly.is_anomaly", {"stringValue": "true"})], [], {"s"}, set())
        self.assertEqual(out["isolation_forest"]["stall_recall"], 1.0)


if __name__ == "__main__":
    unittest.main()
