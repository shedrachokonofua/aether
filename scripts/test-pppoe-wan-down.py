#!/usr/bin/env python3
"""Exercise the provisioned PPPoE WAN Down alert query offline.

The query must ignore OTLP NoRecordedValue markers (Flags bit 0 set) that the
collector writes with Value=0 when a scrape omits gigahub_ppp_*, otherwise a
missing sample reads as a disconnect and pages at 16:01:30 on 2026-12-13.
"""

import argparse
import re
import sys
import unittest
from pathlib import Path

DEFAULT_RULES = (
    Path(__file__).resolve().parents[1]
    / "tofu/k8s-platform/grafana_assets/alerting/rules/network.yml"
)

RULE_UID = "network-pppoe-down"
UID_LINE = re.compile(r"^\s*- uid: " + RULE_UID + r"\s*$")
ANY_UID_LINE = re.compile(r"^\s*- uid:")
RAW_SQL_LITERAL = re.compile(r"^\s*rawSql:\s*\|\s*$")

RULES = DEFAULT_RULES


def rule_block(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    starts = [i for i, line in enumerate(lines) if UID_LINE.match(line)]
    if len(starts) != 1:
        raise ValueError(f"expected exactly one {RULE_UID} rule in {path}, found {len(starts)}")
    start = starts[0]
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if ANY_UID_LINE.match(lines[i]):
            end = i
            break
    return "\n".join(lines[start:end])


def raw_sql(block):
    lines = block.splitlines()
    literals = [i for i, line in enumerate(lines) if RAW_SQL_LITERAL.match(line)]
    if len(literals) != 1:
        raise ValueError("expected exactly one literal rawSql in the rule")
    literal = literals[0]
    indent = len(lines[literal]) - len(lines[literal].lstrip())
    body = []
    for line in lines[literal + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    if not any(line.strip() for line in body):
        raise ValueError("empty rawSql literal")
    content_indent = min(len(line) - len(line.lstrip()) for line in body if line.strip())
    return "\n".join(line[content_indent:] for line in body if line.strip())


def query_value(rows):
    """Model query A: bitAnd(Flags, 1) = 0, then argMax(Value, TimeUnix); None when no rows remain.

    A row is (TimeUnix, Value, Flags), matching otel.otel_metrics_gauge.
    """
    recorded = [row for row in rows if row[2] & 1 == 0]
    if not recorded:
        return None
    return max(recorded, key=lambda row: row[0])[1]


class PppoeWanDownTest(unittest.TestCase):
    def setUp(self):
        self.block = rule_block(RULES)
        self.sql = raw_sql(self.block)

    def test_query_skips_no_recorded_value_markers(self):
        sql = "\n".join(line.split("--", 1)[0] for line in self.sql.splitlines())
        for needle in ("gigahub_ppp_up", "bitAnd(Flags, 1) = 0",
                       "INTERVAL 5 MINUTE", "HAVING count() > 0"):
            self.assertIn(needle, sql)
        self.assertLess(sql.index("bitAnd(Flags, 1) = 0"),
                        sql.index("HAVING count() > 0"))

    def test_rule_semantics_unchanged(self):
        for needle in ("noDataState: OK", "execErrState: Error", "for: 2m",
                       "type: lt", "params: [1]"):
            self.assertIn(needle, self.block)

    def test_query_model(self):
        # A newer marker must not mask the last recorded up=1.
        self.assertEqual(query_value([(1, 1, 0), (2, 0, 1)]), 1)
        # A newer recorded 0 is a real disconnect.
        self.assertEqual(query_value([(1, 1, 0), (2, 0, 0)]), 0)
        # Markers only leave no sample, and noDataState: OK applies.
        self.assertIsNone(query_value([(1, 0, 1), (2, 0, 1)]))
        self.assertIsNone(query_value([]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--path", type=Path, default=DEFAULT_RULES,
                        help="alert rules file to check")
    args, rest = parser.parse_known_args()
    global RULES
    RULES = args.path
    unittest.main(argv=[sys.argv[0], *rest])


if __name__ == "__main__":
    main()
