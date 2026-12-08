#!/usr/bin/env python3
"""Exercise the provisioned VM hostmetrics alert SQL against SQLite fixtures."""

import re
import sqlite3
import unittest
from pathlib import Path


RULES = (Path(__file__).resolve().parents[1] / "tofu/home/kubernetes/grafana/alerting/rules/infra-hosts.yml")
TO_TIME = 1_796_684_900  # Fixed UTC epoch; the query window is the preceding hour.


def rule_sql():
    lines = RULES.read_text(encoding="utf-8").splitlines()
    uid = re.compile(r"^(\s*)- uid: vm-hostmetrics-missing\s*$")
    matches = [i for i, line in enumerate(lines) if uid.match(line)]
    if len(matches) != 1:
        raise ValueError("expected exactly one vm-hostmetrics-missing rule")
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
    sql = sql.replace("$__fromTime", str(TO_TIME - 3600)).replace("$__toTime", str(TO_TIME))
    sql = re.sub(r"\bINTERVAL\s+(\d+)\s+(SECOND|MINUTE|HOUR)\b",
                 lambda m: str(int(m.group(1)) * {"SECOND": 1, "MINUTE": 60, "HOUR": 3600}[m.group(2).upper()]),
                 sql, flags=re.IGNORECASE)
    columns = {
        ("Attributes", "host_name"): "host_name",
        ("Attributes", "state"): "state",
        ("Attributes", "mountpoint"): "mountpoint",
        ("Attributes", "type"): "fs_type",
        ("Attributes", "id"): "guest_id",
        ("ResourceAttributes", "service.instance.id"): "target_id",
    }

    def attribute(match):
        return columns[(match.group(1), match.group(2))]

    sql = re.sub(r"\b(Attributes|ResourceAttributes)\['([^']+)'\]", attribute, sql)
    # ClickHouse scalar WITH is made into a one-row CTE and referenced as a scalar.
    scalar = re.match(r"\s*WITH\s*\(\s*(SELECT\s+.*)\s+LIMIT\s+1\s*\)\s+AS\s+(\w+)\s+(SELECT\s+.*)\Z",
                      sql, flags=re.IGNORECASE | re.DOTALL)
    if not scalar:
        raise ValueError("expected a scalar WITH binding followed by SELECT")
    inner, name, outer = scalar.groups()
    inner = re.sub(r"\bFROM\b", f"AS {name} FROM", inner, count=1, flags=re.IGNORECASE)
    outer = re.sub(rf"\b{re.escape(name)}\b", f"(SELECT {name} FROM scalar_binding)", outer)
    return f"WITH scalar_binding AS ({inner} LIMIT 1) {outer}"


class UniqExactIf:
    def __init__(self):
        self.values = set()

    def step(self, value, condition):
        if condition:
            self.values.add(value)

    def finalize(self):
        return len(self.values)


class CountIf:
    def __init__(self):
        self.count = 0

    def step(self, condition):
        self.count += bool(condition)

    def finalize(self):
        return self.count


class HostmetricsMissingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.query = sqlite_sql(rule_sql())

    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("ATTACH DATABASE ':memory:' AS otel")
        self.db.executescript("""
            CREATE TABLE otel.otel_metrics_sum (
                TimeUnix INTEGER, MetricName TEXT, host_name TEXT, state TEXT,
                mountpoint TEXT, fs_type TEXT, Value REAL
            );
            CREATE TABLE otel.otel_metrics_gauge (
                TimeUnix INTEGER, ServiceName TEXT, MetricName TEXT,
                guest_id TEXT, target_id TEXT, Value REAL
            );
        """)
        # SQLite aggregates over an empty input return NULL rather than zero.
        self.db.create_function("toUInt8", 1, lambda value: int(value or 0))
        self.db.create_function("toFloat64", 1, float)
        self.db.create_aggregate("uniqExactIf", 2, UniqExactIf)
        self.db.create_aggregate("countIf", 1, CountIf)
        self.filesystem("nix-builder", count=159)

    def filesystem(self, host, *, count=1, age=1200, metric="system.filesystem.usage",
                   state="free", mountpoint="/", fs_type="ext4"):
        self.db.executemany(
            "INSERT INTO otel.otel_metrics_sum VALUES (?, ?, ?, ?, ?, ?, ?)",
            [(TO_TIME - age, metric, host, state, mountpoint, fs_type, 1)] * count,
        )

    def power(self, target, *, value=0, age=30, guest="qemu/1033",
              service="proxmox-cluster", metric="pve_up"):
        self.db.execute("INSERT INTO otel.otel_metrics_gauge VALUES (?, ?, ?, ?, ?, ?)",
                        (TO_TIME - age, service, metric, guest, target, value))

    def rows(self):
        return sorted(self.db.execute(self.query).fetchall())

    def stopped(self):
        for target in ("one", "two", "three"):
            self.power(target)

    def test_three_distinct_stopped_targets_suppress_builder(self):
        self.stopped()
        self.assertEqual(self.rows(), [])

    def test_missing_or_stale_power_preserves_builder(self):
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])
        for target in ("one", "two", "three"):
            self.power(target, age=121)
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])

    def test_duplicate_and_blank_targets_do_not_make_quorum(self):
        for target in ("one", "one", "two", "", ""):
            self.power(target)
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])

    def test_running_and_conflicting_samples_preserve_builder(self):
        for target in ("one", "two", "three"):
            self.power(target, value=1)
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])
        self.db.execute("DELETE FROM otel.otel_metrics_gauge")
        self.stopped()
        self.power("one", value=1)
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])

    def test_wrong_guest_service_and_metric_do_not_contribute(self):
        self.power("one")
        self.power("two")
        self.power("wrong-guest", guest="qemu/999")
        self.power("wrong-service", service="other")
        self.power("wrong-metric", metric="other")
        self.assertEqual(self.rows(), [("nix-builder", 159.0)])

    def test_other_hosts_and_filesystem_boundaries(self):
        self.stopped()
        self.filesystem("other-stale", count=7)
        self.filesystem("healthy", age=60)
        self.filesystem("exact-boundary", age=900)
        for fs_type in ("tmpfs", "overlay", "squashfs"):
            self.filesystem("excluded-" + fs_type, fs_type=fs_type)
        self.filesystem("outside-window", age=3601)
        self.filesystem("wrong-metric", metric="other")
        self.filesystem("wrong-state", state="used")
        self.filesystem("wrong-mount", mountpoint="/var")
        self.filesystem("")
        self.assertEqual(self.rows(), [("other-stale", 7.0)])


if __name__ == "__main__":
    unittest.main()
