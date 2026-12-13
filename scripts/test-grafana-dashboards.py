#!/usr/bin/env python3
"""Offline and live-safe validation suite for Aether Grafana dashboards and alerts."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

REPO_ROOT = Path(__file__).resolve().parents[1]
ASSETS_DIR = REPO_ROOT / "tofu/k8s-platform/grafana_assets"
DASHBOARDS_DIR = ASSETS_DIR / "dashboards"
ALERT_RULES_DIR = ASSETS_DIR / "alerting/rules"
FLEET_SQL_PATH = ASSETS_DIR / "sql/workload-regressions.sql"
GRAFANA_URL = os.environ.get("GRAFANA_URL", "https://grafana.home.shdr.ch")

REQUIRED_NEW_ALERTS = {
    "talos-profiler-coverage-missing",
    "otel-profiler-memory-refusals",
    "otel-derived-exporter-failing",
    "otel-servicegraph-drops",
}
REQUIRED_ANNOTATIONS = {"summary", "description", "runbook_url", "evidence_cmd"}


def tofu_indent(spaces: int, text: str) -> str:
    """Replicate OpenTofu indent(spaces, text): indents all lines except the first."""
    pad = " " * spaces
    lines = text.splitlines()
    if not lines:
        return ""
    return "\n".join([lines[0]] + [pad + ln if ln else ln for ln in lines[1:]])


def load_yaml_via_yq(yaml_text: str) -> dict:
    proc = subprocess.run(
        ["yq", "-o", "json", "."],
        input=yaml_text,
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(proc.stdout)


def iter_panels(panels: list[dict]):
    for p in panels:
        yield p
        if isinstance(p.get("panels"), list) and p["panels"]:
            yield from iter_panels(p["panels"])


def collect_links(obj, out: list[str]):
    if isinstance(obj, dict):
        if "url" in obj and isinstance(obj["url"], str):
            out.append(obj["url"])
        for v in obj.values():
            collect_links(v, out)
    elif isinstance(obj, list):
        for item in obj:
            collect_links(item, out)


def validate_offline() -> tuple[list[str], dict[str, dict], dict[str, dict]]:
    errors: list[str] = []
    dashboards: dict[str, dict] = {}
    dash_by_uid: dict[str, dict] = {}

    for path in sorted(DASHBOARDS_DIR.glob("*.json")):
        raw = path.read_text(encoding="utf-8")
        if "otel_private" in raw:
            # Allow prose mentioning exclusion only in text panel markdown; never in any target rawSql.
            pass
        try:
            data = json.loads(raw)
        except json.JSONDecodeError as exc:
            errors.append(f"{path.name}: invalid JSON: {exc}")
            continue
        dashboards[path.name] = data
        uid = data.get("uid")
        if not uid:
            errors.append(f"{path.name}: missing dashboard uid")
        else:
            if uid in dash_by_uid:
                errors.append(f"{path.name}: duplicate dashboard uid {uid!r}")
            dash_by_uid[uid] = data

        seen_ids: set[int] = set()
        strict_ids = path.name in {
            "talos-kubelet-cpu.json",
            "otel-correlation-health.json",
            "incident-landing.json",
            "home.json",
            "kubernetes.json",
        }
        for panel in iter_panels(data.get("panels", [])):
            pid = panel.get("id")
            if pid is None:
                if strict_ids:
                    errors.append(f"{path.name}: panel {panel.get('title')!r} missing id")
            elif pid in seen_ids:
                errors.append(f"{path.name}: duplicate panel id {pid}")
            else:
                seen_ids.add(pid)

            for tgt in panel.get("targets", []):
                sql = tgt.get("rawSql", "")
                if "otel_private" in sql:
                    errors.append(f"{path.name} panel {pid}: forbidden otel_private reference in rawSql")
                ds = tgt.get("datasource")
                if isinstance(ds, dict) and ds.get("type") == "grafana-clickhouse-datasource":
                    if ds.get("uid") != "clickhouse":
                        errors.append(f"{path.name} panel {pid}: unexpected ClickHouse datasource uid {ds.get('uid')!r}")

        for var in data.get("templating", {}).get("list", []):
            if var.get("allValue") == "'__ALL__'":
                errors.append(f"{path.name} var {var.get('name')!r}: double-quoted allValue \"'__ALL__'\" (use \"__ALL__\")")
            q = var.get("query")
            sql = q.get("rawSql", "") if isinstance(q, dict) else (q if isinstance(q, str) else "")
            if "otel_private" in sql:
                errors.append(f"{path.name} var {var.get('name')!r}: forbidden otel_private reference")

    # Verify internal /d/<uid>/... links resolve to provisioned dashboards
    known_uids = set(dash_by_uid.keys())
    for fname in ("talos-kubelet-cpu.json", "otel-correlation-health.json", "incident-landing.json", "home.json", "kubernetes.json"):
        data = dashboards.get(fname)
        if not data:
            errors.append(f"missing expected dashboard {fname}")
            continue
        urls: list[str] = []
        collect_links(data, urls)
        for u in urls:
            m = re.match(r"^/d/([^/?#]+)", u)
            if m and m.group(1) not in known_uids:
                errors.append(f"{fname}: broken dashboard link UID {m.group(1)!r} in {u!r}")

    # Verify required navigation links exist
    for fname in ("home.json", "kubernetes.json"):
        urls = [lnk.get("url", "") for lnk in dashboards.get(fname, {}).get("links", [])]
        for req_uid in ("incident-landing", "talos-kubelet-cpu", "otel-correlation-health"):
            if not any(f"/d/{req_uid}/" in u for u in urls):
                errors.append(f"{fname}: missing top-level link to /d/{req_uid}/")

    # Validate alert rules YAML (after exact grafana.tf __FLEET_SQL__ expansion)
    fleet_sql = FLEET_SQL_PATH.read_text(encoding="utf-8").strip().rstrip(";")
    expanded_fleet = tofu_indent(20, fleet_sql)
    rules_by_uid: dict[str, dict] = {}

    for path in sorted(ALERT_RULES_DIR.glob("*.yml")):
        raw = path.read_text(encoding="utf-8")
        expanded = raw.replace("__FLEET_SQL__", expanded_fleet)
        try:
            doc = load_yaml_via_yq(expanded)
        except Exception as exc:
            errors.append(f"{path.name}: failed to parse expanded YAML: {exc}")
            continue
        for grp in doc.get("groups", []):
            for rule in grp.get("rules", []):
                uid = rule.get("uid")
                if not uid:
                    errors.append(f"{path.name}: rule {rule.get('title')!r} missing uid")
                    continue
                if uid in rules_by_uid:
                    errors.append(f"{path.name}: duplicate alert rule uid {uid!r}")
                rules_by_uid[uid] = rule
                for d in rule.get("data", []):
                    sql = d.get("model", {}).get("rawSql", "")
                    if "otel_private" in sql:
                        errors.append(f"{path.name} rule {uid}: forbidden otel_private reference")

    for uid in sorted(REQUIRED_NEW_ALERTS):
        rule = rules_by_uid.get(uid)
        if not rule:
            errors.append(f"missing required alert rule uid {uid!r}")
            continue
        anns = set((rule.get("annotations") or {}).keys())
        missing = REQUIRED_ANNOTATIONS - anns
        if missing:
            errors.append(f"alert rule {uid!r}: missing annotations {sorted(missing)}")

    cov_rule = rules_by_uid.get("talos-profiler-coverage-missing")
    if cov_rule:
        if cov_rule.get("noDataState") != "Alerting":
            errors.append(f"talos-profiler-coverage-missing: expected noDataState='Alerting', got {cov_rule.get('noDataState')!r}")
        if cov_rule.get("for") != "10m":
            errors.append(f"talos-profiler-coverage-missing: expected for='10m', got {cov_rule.get('for')!r}")

    return errors, dashboards, rules_by_uid


def get_grafana_token() -> str:
    env_tok = os.environ.get("GRAFANA_SA_TOKEN")
    if env_tok:
        return env_tok.strip()
    out = subprocess.check_output(
        ["bash", "-c", f"sops -d {REPO_ROOT / 'secrets/secrets.yml'} | yq -r .grafana_sa_token"],
        text=True,
    )
    return out.strip()


def interpolate_sql(sql: str, variables: dict[str, str], from_ms: int, to_ms: int) -> str:
    from_dt = f"fromUnixTimestamp64Milli({from_ms})"
    to_dt = f"fromUnixTimestamp64Milli({to_ms})"
    s = sql.replace("$__fromTime", from_dt).replace("$__toTime", to_dt)
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", rf"(\1 >= {from_dt} AND \1 <= {to_dt})", s)
    s = re.sub(r"\$__timeInterval\(([^)]+)\)", r"toStartOfInterval(\1, INTERVAL 60 SECOND)", s)

    def repl_var(match: re.Match) -> str:
        name = match.group(1)
        fmt = match.group(2)
        val = variables.get(name, "")
        if fmt == "sqlstring":
            escaped = val.replace("\\", "\\\\").replace("'", "\\'")
            return f"'{escaped}'"
        return val

    s = re.sub(r"\$\{([a-zA-Z0-9_]+)(?::([a-zA-Z0-9_]+))?\}", repl_var, s)
    return s


def query_grafana(token: str, sql: str, from_ms: int, to_ms: int, fmt: int = 1) -> tuple[bool, list[dict] | str]:
    payload = {
        "from": str(from_ms),
        "to": str(to_ms),
        "queries": [
            {
                "datasource": {"type": "grafana-clickhouse-datasource", "uid": "clickhouse"},
                "format": fmt,
                "rawSql": sql,
                "refId": "A",
                "queryType": "sql",
                "editorType": "sql",
            }
        ],
    }
    req = urllib.request.Request(
        f"{GRAFANA_URL}/api/ds/query",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=35) as resp:
            body = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}: {exc.read().decode('utf-8', errors='replace')[:500]}"
    except Exception as exc:
        return False, str(exc)

    res = body.get("results", {}).get("A", {})
    if res.get("error"):
        return False, str(res["error"])
    frames = res.get("frames", [])
    if not frames:
        return True, []
    f = frames[0]
    names = [fld["name"] for fld in f.get("schema", {}).get("fields", [])]
    cols = f.get("data", {}).get("values", [])
    if not names or not cols:
        return True, []
    rows = [dict(zip(names, r)) for r in zip(*cols)]
    return True, rows


def validate_live(dashboards: dict[str, dict], rules_by_uid: dict[str, dict]) -> list[str]:
    errors: list[str] = []
    token = get_grafana_token()
    to_ms = int(time.time() * 1000)
    from_ms = to_ms - 3600 * 1000

    scenarios = {
        "talos-kubelet-cpu.json": [
            ("default_talos_mouse", {"node": "", "target": "talos-mouse"}),
            ("missing_node", {"node": "", "target": "talos-does-not-exist"}),
        ],
        "otel-correlation-health.json": [
            ("all_default", {"environment": "__ALL__", "service": "__ALL__", "k8s_namespace": "__ALL__"}),
            ("siren_ns", {"environment": "__ALL__", "service": "__ALL__", "k8s_namespace": "siren"}),
            ("no_traffic", {"environment": "__ALL__", "service": "service-does-not-exist", "k8s_namespace": "ns-does-not-exist"}),
        ],
        "incident-landing.json": [
            ("all_default", {"service": "__ALL__", "namespace": "__ALL__", "node": "__ALL__", "trace_id": ""}),
            ("missing_node", {"service": "__ALL__", "namespace": "__ALL__", "node": "talos-does-not-exist", "trace_id": ""}),
            ("no_traffic", {"service": "service-does-not-exist", "namespace": "ns-does-not-exist", "node": "__ALL__", "trace_id": ""}),
        ],
    }

    for fname, sc_list in scenarios.items():
        dash = dashboards[fname]
        # Test template variable queries once with default scenario
        default_vars = sc_list[0][1]
        for var in dash.get("templating", {}).get("list", []):
            if var.get("type") != "query":
                continue
            q = var.get("query", {})
            raw_sql = q.get("rawSql", "") if isinstance(q, dict) else str(q)
            sql = interpolate_sql(raw_sql, default_vars, from_ms, to_ms)
            ok, res = query_grafana(token, sql, from_ms, to_ms, fmt=1)
            if not ok:
                errors.append(f"[LIVE] {fname} var {var['name']}: {res}")
            else:
                print(f"  OK var  {fname} :: ${var['name']} -> {len(res)} rows")

        for sc_name, vmap in sc_list:
            for panel in iter_panels(dash.get("panels", [])):
                targets = panel.get("targets") or []
                if not targets:
                    continue
                for tgt in targets:
                    raw_sql = tgt.get("rawSql")
                    if not raw_sql:
                        continue
                    fmt = tgt.get("format", 1)
                    sql = interpolate_sql(raw_sql, vmap, from_ms, to_ms)
                    ok, res = query_grafana(token, sql, from_ms, to_ms, fmt=fmt)
                    if not ok:
                        errors.append(f"[LIVE] {fname} [{sc_name}] P{panel['id']} ({panel['title']}): {res}")
                        continue
                    row_count = len(res)
                    print(f"  OK {fname} [{sc_name}] P{panel['id']} ({panel['title']}): {row_count} rows")

                    # Key semantic assertions
                    if fname == "otel-correlation-health.json" and sc_name == "siren_ns" and panel["id"] in (7, 22, 23):
                        if panel["id"] == 7:
                            ev_cnt = res[0].get("entity_events", 0) if res else 0
                            if not ev_cnt or ev_cnt <= 0:
                                errors.append(f"[LIVE] otel-correlation-health P7 with k8s_namespace='siren' returned {ev_cnt}, expected > 0")
                        elif row_count == 0:
                            errors.append(f"[LIVE] otel-correlation-health P{panel['id']} with k8s_namespace='siren' returned 0 rows, expected > 0")

                    if fname == "incident-landing.json" and sc_name == "all_default" and panel["id"] == 2:
                        if row_count != 4:
                            errors.append(f"[LIVE] incident-landing P2 coverage banner returned {row_count} rows, expected 4 signals")

    # Validate alert SQL live
    for uid in ("talos-workload-cpu-pressure", *sorted(REQUIRED_NEW_ALERTS)):
        rule = rules_by_uid[uid]
        raw_sql = rule["data"][0]["model"]["rawSql"]
        ok, res = query_grafana(token, raw_sql, from_ms, to_ms, fmt=1)
        if not ok:
            errors.append(f"[LIVE] alert {uid}: {res}")
        else:
            print(f"  OK alert {uid}: {len(res)} rows")
            if uid == "talos-profiler-coverage-missing" and len(res) == 0:
                errors.append("[LIVE] alert talos-profiler-coverage-missing returned 0 rows (expected >=1 Talos node)")

    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate Aether Grafana dashboards and alerts.")
    parser.add_argument("--live", action="store_true", help="Also execute panel and alert SQL against live Grafana ClickHouse API (read-only).")
    args = parser.parse_args(argv)

    print("Running offline Grafana dashboard & alert validation...")
    errors, dashboards, rules_by_uid = validate_offline()
    print(f"Checked {len(dashboards)} dashboards and {len(rules_by_uid)} alert rules offline.")

    if args.live and not errors:
        print("Running live read-only ClickHouse SQL validation via Grafana API...")
        errors.extend(validate_live(dashboards, rules_by_uid))

    if errors:
        print("\nVALIDATION FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("\nALL VALIDATIONS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
