#!/usr/bin/env python3
"""Offline ClickHouse check for neo memory and Proxmox host memory alert rules.

Loads tofu/k8s-platform/grafana_assets/alerting/rules/infra-hosts.yml via `yq`
(yq-go), extracts the real `rawSql`, window (`relativeTimeRange.from`),
threshold evaluator, `for`, `noDataState`, `execErrState`, and `severity` for:
  - host-high-memory
  - proxmox-host-oom-kill
  - proxmox-host-memory-stall

Replaces the table names and Grafana time macros with local synthetic tables
and fixed timestamps, executes each query with `clickhouse local`, and checks
every required case. Never connects to Grafana, ClickHouse, or any host.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
RULES_FILE = REPO / "tofu/k8s-platform/grafana_assets/alerting/rules/infra-hosts.yml"

NEO = "192.168.2.205:9100"
OTHER = "192.168.2.201:9100"
TOTAL_BYTES = 128_000_000_000.0

FROM_TS = "2026-12-22 00:00:00.000000000"
TO_TS = "2026-12-22 00:10:00.000000000"

OOM_FROM_TS = "2026-12-22 00:00:00.000000000"
OOM_TO_TS = "2026-12-22 00:15:00.000000000"

STALL_FROM_TS = "2026-12-22 00:00:00.000000000"
STALL_TO_TS = "2026-12-22 00:02:00.000000000"

ALERT_GAUGE_DDL = """
CREATE TABLE alert_metrics_gauge (
    ServiceName LowCardinality(String),
    MetricName LowCardinality(String),
    ResourceAttributes Map(LowCardinality(String), String),
    Attributes Map(LowCardinality(String), String),
    TimeUnix DateTime64(9),
    Value Float64
) ENGINE = Memory;
"""

OTEL_GAUGE_DDL = """
CREATE TABLE otel_metrics_gauge (
    ResourceAttributes Map(LowCardinality(String), String),
    ServiceName LowCardinality(String),
    MetricName String,
    Attributes Map(LowCardinality(String), String),
    StartTimeUnix DateTime64(9),
    TimeUnix DateTime64(9),
    Value Float64,
    Flags UInt32
) ENGINE = Memory;
"""

OTEL_SUM_DDL = """
CREATE TABLE otel_metrics_sum (
    ResourceAttributes Map(LowCardinality(String), String),
    ServiceName LowCardinality(String),
    MetricName String,
    Attributes Map(LowCardinality(String), String),
    StartTimeUnix DateTime64(9),
    TimeUnix DateTime64(9),
    Value Float64,
    Flags UInt32
) ENGINE = Memory;
"""


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def load_rules(path: Path) -> dict[str, dict[str, Any]]:
    proc = subprocess.run(
        ["yq", "-o=json", str(path)],
        check=False,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        fail(f"yq failed on {path}: {proc.stderr.strip()}")
    doc = json.loads(proc.stdout)
    rules: dict[str, dict[str, Any]] = {}
    for group in doc.get("groups", []):
        for rule in group.get("rules", []):
            rules[rule["uid"]] = rule
    return rules


def extract_rule_parts(rule: dict[str, Any]) -> dict[str, Any]:
    uid = rule["uid"]
    data_by_ref = {item["refId"]: item for item in rule["data"]}
    query_item = data_by_ref["A"]
    thresh_item = data_by_ref["C"]
    cond = thresh_item["model"]["conditions"][0]["evaluator"]
    return {
        "uid": uid,
        "raw_sql": query_item["model"]["rawSql"],
        "window_seconds": query_item["relativeTimeRange"]["from"],
        "op": cond["type"],
        "threshold": float(cond["params"][0]),
        "for": rule["for"],
        "no_data_state": rule["noDataState"],
        "exec_err_state": rule["execErrState"],
        "severity": rule["labels"]["severity"],
    }


def eval_threshold(value: float, op: str, threshold: float) -> bool:
    if op == "gt":
        return value > threshold
    if op == "lt":
        return value < threshold
    if op == "gte":
        return value >= threshold
    if op == "lte":
        return value <= threshold
    fail(f"unsupported evaluator type {op!r}")
    raise AssertionError("unreachable")


def run_clickhouse(ddl_and_inserts: str, query: str) -> list[dict[str, Any]]:
    script = f"{ddl_and_inserts}\n{query}\nFORMAT JSONEachRow;\n"
    proc = subprocess.run(
        ["clickhouse", "local", "--multiquery"],
        input=script,
        check=False,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        fail(f"clickhouse local failed:\n{proc.stderr.strip()}\nSQL:\n{query}")
    rows: list[dict[str, Any]] = []
    for line in proc.stdout.splitlines():
        line = line.strip()
        if line:
            rows.append(json.loads(line))
    return rows


def rewrite_query(raw_sql: str, from_ts: str, to_ts: str) -> str:
    sql = raw_sql.strip().rstrip(";")
    sql = sql.replace("aether.alert_metrics_gauge", "alert_metrics_gauge")
    sql = sql.replace("otel.otel_metrics_gauge", "otel_metrics_gauge")
    sql = sql.replace("otel.otel_metrics_sum", "otel_metrics_sum")
    sql = sql.replace("$__fromTime", f"toDateTime64('{from_ts}', 9)")
    sql = sql.replace("$__toTime", f"toDateTime64('{to_ts}', 9)")
    return sql


def host_mem_insert(instance: str, metric: str, value: float, ts: str = "2026-12-22 00:05:00.000000000") -> str:
    return (
        "INSERT INTO alert_metrics_gauge VALUES "
        f"('proxmox-hosts-node', '{metric}', map('service.instance.id', '{instance}'), "
        f"map(), toDateTime64('{ts}', 9), {value});"
    )


def pve_up_insert(source: str, value: float, ts: str = "2026-12-22 00:05:00.000000000") -> str:
    return (
        "INSERT INTO alert_metrics_gauge VALUES "
        f"('proxmox-cluster', 'pve_up', map('service.instance.id', '{source}'), "
        f"map('id', 'qemu/1033'), toDateTime64('{ts}', 9), {value});"
    )


def oom_insert(
    instance: str,
    value: float,
    ts: str,
    start_ts: str = "2026-12-20 00:00:00.000000000",
    flags: int = 0,
) -> str:
    return (
        "INSERT INTO otel_metrics_gauge VALUES "
        f"(map('service.instance.id', '{instance}'), 'proxmox-hosts-node', 'node_vmstat_oom_kill', "
        f"map(), toDateTime64('{start_ts}', 9), toDateTime64('{ts}', 9), {value}, {flags});"
    )


def stall_insert(
    instance: str,
    value: float,
    ts: str,
    start_ts: str = "2026-12-20 00:00:00.000000000",
    flags: int = 0,
) -> str:
    return (
        "INSERT INTO otel_metrics_sum VALUES "
        f"(map('service.instance.id', '{instance}'), 'proxmox-hosts-node', "
        f"'node_pressure_memory_stalled_seconds_total', "
        f"map(), toDateTime64('{start_ts}', 9), toDateTime64('{ts}', 9), {value}, {flags});"
    )


def assert_eq(case: str, actual: Any, expected: Any) -> None:
    if actual != expected:
        fail(f"[{case}] expected {expected!r}, got {actual!r}")


def check_metadata(parts: dict[str, Any], expected: dict[str, Any]) -> None:
    for key, exp in expected.items():
        assert_eq(f"{parts['uid']}.{key}", parts[key], exp)


def firing_instances(rows: list[dict[str, Any]], op: str, threshold: float) -> dict[str, float]:
    return {
        row["instance"]: float(row["value"])
        for row in rows
        if row["value"] is not None and eval_threshold(float(row["value"]), op, threshold)
    }


def run_host_high_memory_cases(parts: dict[str, Any]) -> int:
    check_metadata(
        parts,
        {
            "window_seconds": 600,
            "op": "gt",
            "threshold": 90.0,
            "for": "5m",
            "no_data_state": "OK",
            "exec_err_state": "Error",
            "severity": "warning",
        },
    )
    if "aether.alert_metrics_gauge" not in parts["raw_sql"]:
        fail("host-high-memory must read aether.alert_metrics_gauge")
    query = rewrite_query(parts["raw_sql"], FROM_TS, TO_TS)

    def eval_case(inserts: list[str]) -> list[dict[str, Any]]:
        return run_clickhouse(ALERT_GAUGE_DDL + "\n".join(inserts), query)

    def neo_mem(avail: float) -> list[str]:
        return [
            host_mem_insert(NEO, "node_memory_MemTotal_bytes", TOTAL_BYTES),
            host_mem_insert(NEO, "node_memory_MemAvailable_bytes", avail),
        ]

    # 1. Builder off, above 90% used -> row stays and fires.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [pve_up_insert("s1", 0), pve_up_insert("s2", 0), pve_up_insert("s3", 0)]
    )
    assert_eq("builder_off_above_90_rows", {r["instance"] for r in rows}, {NEO})
    assert_eq("builder_off_above_90_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), {NEO})

    # 2. Builder off, below 90% used -> row stays with value < 90, does not fire.
    rows = eval_case(
        neo_mem(20_000_000_000.0)
        + [pve_up_insert("s1", 0), pve_up_insert("s2", 0), pve_up_insert("s3", 0)]
    )
    assert_eq("builder_off_below_90_rows", {r["instance"] for r in rows}, {NEO})
    assert_eq("builder_off_below_90_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), set())

    # 3. Builder on (3 sources = 1), neo mean avail above 4 GB (7 GB) -> dropped.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [pve_up_insert("s1", 1), pve_up_insert("s2", 1), pve_up_insert("s3", 1)]
    )
    assert_eq("builder_on_above_4gb", rows, [])

    # 4. Builder on, neo mean avail equal to 4,000,000,000 -> dropped.
    rows = eval_case(
        [
            host_mem_insert(NEO, "node_memory_MemTotal_bytes", TOTAL_BYTES),
            host_mem_insert(NEO, "node_memory_MemAvailable_bytes", 3_500_000_000.0, "2026-12-22 00:02:00.000000000"),
            host_mem_insert(NEO, "node_memory_MemAvailable_bytes", 4_500_000_000.0, "2026-12-22 00:08:00.000000000"),
            pve_up_insert("s1", 1),
            pve_up_insert("s2", 1),
            pve_up_insert("s3", 1),
        ]
    )
    assert_eq("builder_on_equal_4gb", rows, [])

    # 5. Builder on, neo mean avail below 4,000,000,000 -> stays and fires.
    rows = eval_case(
        neo_mem(3_999_999_999.0)
        + [pve_up_insert("s1", 1), pve_up_insert("s2", 1), pve_up_insert("s3", 1)]
    )
    assert_eq("builder_on_below_4gb_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), {NEO})

    # 6. Only two sources reporting 1 (plus empty source id) -> stays and fires.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [pve_up_insert("s1", 1), pve_up_insert("s2", 1), pve_up_insert("", 1)]
    )
    assert_eq("two_sources_only_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), {NEO})

    # 7. Missing builder data -> keeps 90% rule, stays and fires.
    rows = eval_case(neo_mem(7_000_000_000.0))
    assert_eq("missing_builder_data_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), {NEO})

    # 8. Three sources on plus one stale off source -> dropped.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [
            pve_up_insert("s1", 1, "2026-12-22 00:01:00.000000000"),
            pve_up_insert("s2", 1, "2026-12-22 00:05:00.000000000"),
            pve_up_insert("s3", 1, "2026-12-22 00:09:00.000000000"),
            pve_up_insert("stale", 0, "2026-12-22 00:09:30.000000000"),
        ]
    )
    assert_eq("three_on_one_stale_off", rows, [])

    # 9. Another host over 90% while builder is on -> neo dropped, other host stays and fires.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [
            host_mem_insert(OTHER, "node_memory_MemTotal_bytes", TOTAL_BYTES),
            host_mem_insert(OTHER, "node_memory_MemAvailable_bytes", 7_000_000_000.0),
            pve_up_insert("s1", 1),
            pve_up_insert("s2", 1),
            pve_up_insert("s3", 1),
        ]
    )
    assert_eq("other_host_while_builder_on_rows", {r["instance"] for r in rows}, {OTHER})
    assert_eq("other_host_while_builder_on_firing", set(firing_instances(rows, parts["op"], parts["threshold"])), {OTHER})

    # 10. Builder samples outside the 10-minute window do not count.
    rows = eval_case(
        neo_mem(7_000_000_000.0)
        + [
            pve_up_insert("s1", 1, "2026-12-21 23:59:59.000000000"),
            pve_up_insert("s2", 1, "2026-12-22 00:05:00.000000000"),
            pve_up_insert("s3", 1, "2026-12-22 00:06:00.000000000"),
        ]
    )
    assert_eq("out_of_window_source_ignored", set(firing_instances(rows, parts["op"], parts["threshold"])), {NEO})

    return 10


def run_oom_cases(parts: dict[str, Any]) -> int:
    check_metadata(
        parts,
        {
            "window_seconds": 900,
            "op": "gt",
            "threshold": 0.0,
            "for": "0s",
            "no_data_state": "OK",
            "exec_err_state": "Error",
            "severity": "warning",
        },
    )
    if "otel.otel_metrics_gauge" not in parts["raw_sql"]:
        fail("proxmox-host-oom-kill must read otel.otel_metrics_gauge")
    if "StartTimeUnix" in parts["raw_sql"]:
        fail("proxmox-host-oom-kill must not reference StartTimeUnix")
    query = rewrite_query(parts["raw_sql"], OOM_FROM_TS, OOM_TO_TS)

    def eval_case(inserts: list[str]) -> list[dict[str, Any]]:
        return run_clickhouse(OTEL_GAUGE_DDL + "\n".join(inserts), query)

    # 1. A new out-of-memory kill on any Proxmox host fires.
    rows = eval_case(
        [
            oom_insert(NEO, 2, "2026-12-22 00:01:00.000000000"),
            oom_insert(NEO, 2, "2026-12-22 00:02:00.000000000"),
            oom_insert(OTHER, 4, "2026-12-22 00:01:00.000000000"),
            oom_insert(OTHER, 5, "2026-12-22 00:05:00.000000000"),
        ]
    )
    fired = firing_instances(rows, parts["op"], parts["threshold"])
    assert_eq("oom_new_kill_firing", fired, {OTHER: 1.0})

    # 2. Counter reset (drop to non-zero value) adds 0, not the new value.
    rows = eval_case(
        [
            oom_insert(NEO, 10, "2026-12-22 00:01:00.000000000"),
            oom_insert(NEO, 3, "2026-12-22 00:05:00.000000000"),
            oom_insert(NEO, 3, "2026-12-22 00:10:00.000000000"),
        ]
    )
    assert_eq("oom_counter_reset_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 3. Reboot gap (StartTimeUnix changes, counter drops to 0) adds 0.
    rows = eval_case(
        [
            oom_insert(NEO, 5, "2026-12-22 00:01:00.000000000", start_ts="2026-12-01 00:00:00.000000000"),
            oom_insert(NEO, 5, "2026-12-22 00:02:00.000000000", start_ts="2026-12-01 00:00:00.000000000"),
            oom_insert(NEO, 0, "2026-12-22 00:08:00.000000000", start_ts="2026-12-22 00:07:30.000000000"),
            oom_insert(NEO, 0, "2026-12-22 00:09:00.000000000", start_ts="2026-12-22 00:07:30.000000000"),
        ]
    )
    assert_eq("oom_reboot_gap_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 4. Reboot gap where counter is already 1 at first post-reboot sample adds 0.
    rows = eval_case(
        [
            oom_insert(NEO, 5, "2026-12-22 00:01:00.000000000", start_ts="2026-12-01 00:00:00.000000000"),
            oom_insert(NEO, 1, "2026-12-22 00:08:00.000000000", start_ts="2026-12-22 00:07:30.000000000"),
        ]
    )
    assert_eq("oom_reboot_nonzero_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 5. NoRecordedValue marker (Flags bit 1) followed by the old value adds 0.
    rows = eval_case(
        [
            oom_insert(NEO, 5, "2026-12-22 00:01:00.000000000", flags=0),
            oom_insert(NEO, 0, "2026-12-22 00:02:00.000000000", flags=1),
            oom_insert(NEO, 5, "2026-12-22 00:03:00.000000000", flags=0),
        ]
    )
    assert_eq("oom_no_recorded_value_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 6. NoRecordedValue marker with combined flag bits (e.g. Flags=3) is also ignored.
    rows = eval_case(
        [
            oom_insert(NEO, 5, "2026-12-22 00:01:00.000000000", flags=0),
            oom_insert(NEO, 0, "2026-12-22 00:02:00.000000000", flags=3),
            oom_insert(NEO, 5, "2026-12-22 00:03:00.000000000", flags=0),
        ]
    )
    assert_eq("oom_flags_bit1_combined_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    return 6


def run_stall_cases(parts: dict[str, Any]) -> int:
    check_metadata(
        parts,
        {
            "window_seconds": 120,
            "op": "gt",
            "threshold": 1.0,
            "for": "5m",
            "no_data_state": "OK",
            "exec_err_state": "Error",
            "severity": "warning",
        },
    )
    if "otel.otel_metrics_sum" not in parts["raw_sql"]:
        fail("proxmox-host-memory-stall must read otel.otel_metrics_sum")
    if "StartTimeUnix" in parts["raw_sql"]:
        fail("proxmox-host-memory-stall must not reference StartTimeUnix")
    query = rewrite_query(parts["raw_sql"], STALL_FROM_TS, STALL_TO_TS)

    def eval_case(inserts: list[str]) -> list[dict[str, Any]]:
        return run_clickhouse(OTEL_SUM_DDL + "\n".join(inserts), query)

    # 1. Sustained stall (> 1% over 120s: +1.8s in 90s = 2.0%) fires for affected host.
    rows = eval_case(
        [
            stall_insert(NEO, 10.0, "2026-12-22 00:00:15.000000000"),
            stall_insert(NEO, 10.6, "2026-12-22 00:00:45.000000000"),
            stall_insert(NEO, 11.2, "2026-12-22 00:01:15.000000000"),
            stall_insert(NEO, 11.8, "2026-12-22 00:01:45.000000000"),
            stall_insert(OTHER, 20.0, "2026-12-22 00:00:15.000000000"),
            stall_insert(OTHER, 20.5, "2026-12-22 00:01:45.000000000"),
        ]
    )
    fired = firing_instances(rows, parts["op"], parts["threshold"])
    assert_eq("stall_sustained_hosts", set(fired), {NEO})
    if abs(fired[NEO] - 2.0) > 1e-6:
        fail(f"[stall_sustained_value] expected ~2.0, got {fired[NEO]}")

    # 2. Short spike (+0.5s in 90s = 0.556%) stays below 1% and does not fire.
    rows = eval_case(
        [
            stall_insert(NEO, 10.0, "2026-12-22 00:00:15.000000000"),
            stall_insert(NEO, 10.5, "2026-12-22 00:00:45.000000000"),
            stall_insert(NEO, 10.5, "2026-12-22 00:01:15.000000000"),
            stall_insert(NEO, 10.5, "2026-12-22 00:01:45.000000000"),
        ]
    )
    assert_eq("stall_short_spike_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 3. Fewer than two samples emits no row.
    rows = eval_case([stall_insert(NEO, 10.0, "2026-12-22 00:00:30.000000000")])
    assert_eq("stall_single_sample_no_row", rows, [])

    # 4. Two samples with identical timestamp emit no row (no division by zero).
    rows = eval_case(
        [
            stall_insert(NEO, 10.0, "2026-12-22 00:00:30.000000000"),
            stall_insert(NEO, 12.0, "2026-12-22 00:00:30.000000000"),
        ]
    )
    assert_eq("stall_zero_elapsed_no_row", rows, [])

    # 5. Counter reset (drop from 50.0 to 5.0) adds 0, not 5.0.
    rows = eval_case(
        [
            stall_insert(NEO, 50.0, "2026-12-22 00:00:15.000000000"),
            stall_insert(NEO, 50.0, "2026-12-22 00:00:45.000000000"),
            stall_insert(NEO, 5.0, "2026-12-22 00:01:15.000000000"),
            stall_insert(NEO, 5.0, "2026-12-22 00:01:45.000000000"),
        ]
    )
    assert_eq("stall_counter_reset_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 6. Reboot gap (StartTimeUnix changes, counter drops to 0) adds 0.
    rows = eval_case(
        [
            stall_insert(NEO, 50.0, "2026-12-22 00:00:15.000000000", start_ts="2026-12-01 00:00:00.000000000"),
            stall_insert(NEO, 50.0, "2026-12-22 00:00:30.000000000", start_ts="2026-12-01 00:00:00.000000000"),
            stall_insert(NEO, 0.0, "2026-12-22 00:01:30.000000000", start_ts="2026-12-22 00:01:15.000000000"),
            stall_insert(NEO, 0.0, "2026-12-22 00:01:45.000000000", start_ts="2026-12-22 00:01:15.000000000"),
        ]
    )
    assert_eq("stall_reboot_gap_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    # 7. NoRecordedValue marker (Flags bit 1) followed by the old value adds 0.
    rows = eval_case(
        [
            stall_insert(NEO, 10.0, "2026-12-22 00:00:15.000000000", flags=0),
            stall_insert(NEO, 0.0, "2026-12-22 00:00:45.000000000", flags=1),
            stall_insert(NEO, 10.0, "2026-12-22 00:01:15.000000000", flags=0),
        ]
    )
    assert_eq("stall_no_recorded_value_firing", firing_instances(rows, parts["op"], parts["threshold"]), {})

    return 7


def main() -> None:
    if not RULES_FILE.is_file():
        fail(f"rules file not found: {RULES_FILE}")
    rules = load_rules(RULES_FILE)
    required = ["host-high-memory", "proxmox-host-oom-kill", "proxmox-host-memory-stall"]
    missing = [uid for uid in required if uid not in rules]
    if missing:
        fail(f"missing rules in {RULES_FILE}: {', '.join(missing)}")

    count = 0
    count += run_host_high_memory_cases(extract_rule_parts(rules["host-high-memory"]))
    count += run_oom_cases(extract_rule_parts(rules["proxmox-host-oom-kill"]))
    count += run_stall_cases(extract_rule_parts(rules["proxmox-host-memory-stall"]))
    print(f"ok: all {count} alert SQL test cases passed via clickhouse local")


if __name__ == "__main__":
    main()
