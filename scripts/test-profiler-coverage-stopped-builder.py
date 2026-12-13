#!/usr/bin/env python3
"""Assert the Talos Profiler Coverage Missing rule ignores a confirmed-stopped nix-builder."""

import re
import sys
from pathlib import Path


RULES = Path(__file__).resolve().parents[1] / "tofu/k8s-platform/grafana_assets/alerting/rules/workload-cpu.yml"
UID = "talos-profiler-coverage-missing"

REQUIRED = [
    "aether.alert_metrics_gauge",
    "MetricName = 'pve_up'",
    "Attributes['id'] = 'qemu/1033'",
    "node = 'nix-builder'",
    ">= 3",
    "countIf(Value != 0) = 0",
    "INTERVAL 27 MINUTE",
    "noDataState: Alerting",
    "execErrState: Error",
    "for: 10m",
    "params: [0]",
]


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def rule_bounds(lines, start):
    end = len(lines)
    for i in range(start + 1, len(lines)):
        if re.match(r"^\s*- uid:", lines[i]):
            end = i
            break
    return start, end


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else RULES
    lines = path.read_text(encoding="utf-8").splitlines()

    starts = [i for i, line in enumerate(lines) if re.match(r"^\s*- uid:\s*" + re.escape(UID) + r"\s*$", line)]
    if len(starts) != 1:
        fail(f"expected exactly one rule uid {UID}, found {len(starts)}")
    start, end = rule_bounds(lines, starts[0])
    block = "\n".join(lines[start:end])

    if block.count("__FLEET_SQL__") != 1:
        fail(f"expected exactly one __FLEET_SQL__ in the rule, found {block.count('__FLEET_SQL__')}")
    for needle in REQUIRED:
        if needle not in block:
            fail(f"rule is missing {needle!r}")

    fleet = block.index("__FLEET_SQL__")
    where_not = block.find("WHERE NOT")
    group_by = block.find("GROUP BY node")
    if where_not < 0:
        fail("rule is missing the WHERE NOT suppression clause")
    if group_by < 0:
        fail("rule is missing GROUP BY node")
    if not fleet < where_not < group_by:
        fail("WHERE NOT clause must sit after __FLEET_SQL__ and before GROUP BY node")

    preceding = [i for i in range(start) if re.match(r"^\s*- uid:", lines[i])]
    if not preceding:
        fail(f"no rule precedes {UID}, so rules[0] cannot be checked")
    prev_start = preceding[-1]
    prev_end = start
    while prev_end > prev_start and not lines[prev_end - 1].strip():
        prev_end -= 1
    while prev_end > prev_start and lines[prev_end - 1].lstrip().startswith("#"):
        prev_end -= 1
    prev_block = "\n".join(lines[prev_start:prev_end])
    if "qemu/1033" in prev_block:
        fail("the preceding rule (rules[0]) must not mention qemu/1033")

    print(f"ok: {UID} suppresses nix-builder only while pve_up qemu/1033 is stopped on >=3 instances")


if __name__ == "__main__":
    main()
