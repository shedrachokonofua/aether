#!/usr/bin/env python3
"""Exercise the provisioned GPU temperature alert SQL against SQLite fixtures."""

import re
import sqlite3
import unittest
from pathlib import Path


RULES = Path(__file__).resolve().parents[1] / "tofu/home/kubernetes/grafana/alerting/rules/infra-services.yml"
CUTOFF = 1_796_684_600


def rule_sql():
    lines = RULES.read_text(encoding="utf-8").splitlines()
    uid = re.compile(r"^(\s*)- uid: gpu-high-temp\s*$")
    matches = [i for i, line in enumerate(lines) if uid.match(line)]
    if len(matches) != 1:
        raise ValueError("expected exactly one gpu-high-temp rule")
    start = matches[0]
    rule_indent = len(uid.match(lines[start]).group(1))
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if re.match(r"^\s*- uid:", lines[i]) and len(lines[i]) - len(lines[i].lstrip()) <= rule_indent:
            end = i
            break
    ref_a = re.compile(r"^(\s*)- refId: A\s*$")
    refs = [i for i in range(start + 1, end) if ref_a.match(lines[i])]
    if len(refs) != 1:
        raise ValueError("expected exactly one query A in the rule")
    ref = refs[0]
    ref_indent = len(ref_a.match(lines[ref]).group(1))
    ref_end = end
    for i in range(ref + 1, end):
        if re.match(r"^\s*- refId:", lines[i]) and len(lines[i]) - len(lines[i].lstrip()) <= ref_indent:
            ref_end = i
            break
    literals = [i for i in range(ref + 1, ref_end) if re.match(r"^\s*rawSql:\s*\|\s*$", lines[i])]
    if len(literals) != 1:
        raise ValueError("expected exactly one literal rawSql in query A")
    literal = literals[0]
    indent = len(lines[literal]) - len(lines[literal].lstrip())
    block = []
    for line in lines[literal + 1:ref_end]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        block.append(line)
    if not any(line.strip() for line in block):
        raise ValueError("empty rawSql literal")
    content_indent = min(len(line) - len(line.lstrip()) for line in block if line.strip())
    return "\n".join(line[content_indent:] for line in block).strip()


def sqlite_sql(sql):
    return (sql.replace("Attributes['Hostname']", "hostname_attr")
            .replace("Attributes['gpu']", "gpu_attr")
            .replace("now() - INTERVAL 5 MINUTE", str(CUTOFF)))


class ArgMax:
    def __init__(self):
        self.time = None
        self.value = None

    def step(self, value, time):
        if time is not None and (self.time is None or time > self.time):
            self.time = time
            self.value = value

    def finalize(self):
        return self.value


class GpuHighTemperatureTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("ATTACH DATABASE ':memory:' AS otel")
        self.db.execute("""CREATE TABLE otel.otel_metrics_gauge (
            hostname_attr TEXT, gpu_attr TEXT, Value REAL, TimeUnix INTEGER,
            Flags INTEGER, ServiceName TEXT, MetricName TEXT
        )""")
        self.db.create_function("bitAnd", 2, lambda left, right: left & right)
        self.db.create_aggregate("argMax", 2, ArgMax)

    def sample(self, host, gpu, value, time, flags=0,
               service="dcgm-exporter", metric="DCGM_FI_DEV_GPU_TEMP"):
        self.db.execute("INSERT INTO otel.otel_metrics_gauge VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (host, gpu, value, time, flags, service, metric))

    def rows(self):
        return sorted(self.db.execute(sqlite_sql(rule_sql())).fetchall())

    def test_same_timestamp_in_both_insertion_orders(self):
        for stale_first in (False, True):
            with self.subTest(stale_first=stale_first):
                self.db.execute("DELETE FROM otel.otel_metrics_gauge")
                samples = [(87, 0), (0, 1)]
                if stale_first:
                    samples.reverse()
                for value, flags in samples:
                    self.sample("neo", "0", value, CUTOFF + 10, flags)
                self.assertEqual(self.rows(), [("neo", "0", 87)])

    def test_newer_stale_then_later_recorded(self):
        self.sample("neo", "0", 88, CUTOFF + 10)
        self.sample("neo", "0", 0, CUTOFF + 20, 1)
        self.assertEqual(self.rows(), [("neo", "0", 88)])
        self.sample("neo", "0", 52, CUTOFF + 30)
        self.assertEqual(self.rows(), [("neo", "0", 52)])

    def test_filtering_and_grouping(self):
        self.sample("neo", "0", 87, CUTOFF + 10)
        self.sample("neo", "1", 70, CUTOFF + 10)
        self.sample("smith", "0", 36, CUTOFF + 10)
        self.sample("stale", "0", 0, CUTOFF + 10, 1)
        self.sample("old", "0", 99, CUTOFF)
        self.sample("old", "1", 99, CUTOFF - 1)
        self.sample("other-service", "0", 99, CUTOFF + 10, service="other")
        self.sample("other-metric", "0", 99, CUTOFF + 10, metric="other")
        self.sample("neo", "0", 99, CUTOFF + 20, service="other")
        self.sample("neo", "0", 99, CUTOFF + 20, metric="other")
        self.assertEqual(self.rows(), [("neo", "0", 87), ("neo", "1", 70), ("smith", "0", 36)])

    def test_recorded_zero_and_unrelated_flag(self):
        self.sample("neo", "0", 0, CUTOFF + 10)
        self.sample("smith", "0", 42, CUTOFF + 10, 2)
        self.assertEqual(self.rows(), [("neo", "0", 0), ("smith", "0", 42)])


if __name__ == "__main__":
    unittest.main()
