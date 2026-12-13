#!/usr/bin/env python3
"""Offline read-only OTLP correlation verification harness for Aether.

Validates full request lifecycle telemetry from offline OTLP JSON/NDJSON
fixtures (traces, logs, metrics, profiles) with zero network, credential, or
infrastructure access.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from dataclasses import dataclass, field
import hashlib
import json
from pathlib import Path
import re
import sys
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

TRACE_ID_RE = re.compile(r"^[0-9a-fA-F]{32}$")
SPAN_ID_RE = re.compile(r"^[0-9a-fA-F]{16}$")
ZERO_TRACE_ID, ZERO_SPAN_ID = "0" * 32, "0" * 16

DEFAULT_CLOCK_SKEW_MS = 50
DEFAULT_EXEMPLAR_WINDOW_SEC = 7200  # 2h lookup window per aether-otel-plan.md

DEFAULT_REDACTION_MARKERS = (
    "AETHER_REDACT_MARKER_", "SYNTHETIC_SECRET_", "TEST_BEARER_TOKEN_",
    "TEST_SQL_SECRET_", "TEST_PROMPT_MARKER_", "TEST_ENV_SECRET_",
)
REDACTED_PLACEHOLDERS = {"[redacted]", "redacted", "***", "<redacted>", "[filtered]"}
FORBIDDEN_METRIC_DIMENSIONS = {
    "trace_id", "trace.id", "traceId", "span_id", "span.id", "spanId",
    "k8s.pod.uid", "pod_uid", "user.id", "enduser.id", "user_id",
    "url.full", "url.path", "url.query", "http.url", "http.target",
}
SENSITIVE_ATTR_KEYS = {
    "http.request.header.authorization", "http.request.header.cookie",
    "http.request.header.set_cookie", "http.request.header.x_api_key",
    "url.query", "process.environ", "gen_ai.prompt", "gen_ai.completion",
    "gen_ai.input.messages", "gen_ai.output.messages", "gen_ai.tool.call.arguments",
}
SENSITIVE_ATTR_PREFIXES = ("process.environment_variable.", "process.env.")
SECRET_VALUE_PATTERNS = (
    ("bearer_token", re.compile(r"\bBearer\s+(?!\[?REDACTED\]?|\*\*\*)([A-Za-z0-9._~+/=-]{8,})", re.I)),
    ("basic_auth", re.compile(r"\bBasic\s+(?!\[?REDACTED\]?|\*\*\*)([A-Za-z0-9+/=]{8,})", re.I)),
    ("aws_key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("private_key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    ("query_or_kv_secret", re.compile(r"(?:[?&\s]|^)(?:password|passwd|secret|token|api_key|apikey|access_token)=([^&\s\"']{3,})", re.I)),
)
WORKLOAD_ATTR_KEYS = (
    "k8s.deployment.name", "k8s.statefulset.name", "k8s.daemonset.name",
    "k8s.job.name", "k8s.cronjob.name", "k8s.workload.name",
)
K8S_POD_INDICATOR_KEYS = ("k8s.pod.name", "k8s.pod.uid", "k8s.namespace.name", *WORKLOAD_ATTR_KEYS)
NON_REQUEST_LOG_SERVICES = {
    "systemd-journald", "journald", "auditd", "hubble", "cilium-agent", "kube-apiserver-audit",
}
NON_REQUEST_LOG_KINDS = {"journal", "audit", "network", "system", "lifecycle", "startup"}
HYPERVISOR_PROCS = {
    "qemu", "qemu-system-x86_64", "qemu-system-aarch64",
    "cloud-hypervisor", "kata-runtime", "containerd-shim-kata-v2",
}
SPAN_KIND_MAP = {
    0: "UNSPECIFIED", 1: "INTERNAL", 2: "SERVER", 3: "CLIENT", 4: "PRODUCER", 5: "CONSUMER",
    "SPAN_KIND_UNSPECIFIED": "UNSPECIFIED", "SPAN_KIND_INTERNAL": "INTERNAL",
    "SPAN_KIND_SERVER": "SERVER", "SPAN_KIND_CLIENT": "CLIENT",
    "SPAN_KIND_PRODUCER": "PRODUCER", "SPAN_KIND_CONSUMER": "CONSUMER",
    "UNSPECIFIED": "UNSPECIFIED", "INTERNAL": "INTERNAL", "SERVER": "SERVER",
    "CLIENT": "CLIENT", "PRODUCER": "PRODUCER", "CONSUMER": "CONSUMER",
}
STATUS_CODE_MAP = {
    0: "UNSET", 1: "OK", 2: "ERROR",
    "STATUS_CODE_UNSET": "UNSET", "STATUS_CODE_OK": "OK", "STATUS_CODE_ERROR": "ERROR",
    "UNSET": "UNSET", "OK": "OK", "ERROR": "ERROR",
}


@dataclass
class CheckResult:
    name: str
    passed: bool = True
    failures: List[str] = field(default_factory=list)
    warnings: List[str] = field(default_factory=list)
    metrics: Dict[str, Any] = field(default_factory=dict)

    def fail(self, message: str) -> None:
        self.passed = False
        self.failures.append(message)

    def warn(self, message: str) -> None:
        self.warnings.append(message)

    def to_dict(self) -> Dict[str, Any]:
        return {
            "name": self.name, "passed": self.passed,
            "failures": self.failures, "warnings": self.warnings, "metrics": self.metrics,
        }


@dataclass
class SpanRecord:
    trace_id: str
    span_id: str
    parent_span_id: str
    name: str
    kind: str
    start_ns: int
    end_ns: int
    status: str
    resource: Dict[str, Any]
    scope: Dict[str, Any]
    attributes: Dict[str, Any]
    events: List[Dict[str, Any]]
    raw: Dict[str, Any]


@dataclass
class LogRecord:
    trace_id: str
    span_id: str
    time_ns: int
    severity: str
    body: Any
    resource: Dict[str, Any]
    scope: Dict[str, Any]
    attributes: Dict[str, Any]
    raw: Dict[str, Any]


@dataclass
class MetricRecord:
    name: str
    unit: str
    kind: str
    resource: Dict[str, Any]
    scope: Dict[str, Any]
    data_points: List[Dict[str, Any]]
    raw: Dict[str, Any]


@dataclass
class TelemetryBundle:
    spans: List[SpanRecord] = field(default_factory=list)
    logs: List[LogRecord] = field(default_factory=list)
    metrics: List[MetricRecord] = field(default_factory=list)
    profile_batches: List[Dict[str, Any]] = field(default_factory=list)
    raw_docs: List[Dict[str, Any]] = field(default_factory=list)


def unwrap_any_value(value: Any) -> Any:
    if not isinstance(value, dict):
        return value
    if "stringValue" in value:
        return value["stringValue"]
    if "intValue" in value:
        try:
            return int(value["intValue"])
        except (TypeError, ValueError):
            return value["intValue"]
    if "doubleValue" in value:
        return float(value["doubleValue"])
    if "boolValue" in value:
        return bool(value["boolValue"])
    if "bytesValue" in value:
        return value["bytesValue"]
    if "arrayValue" in value:
        return [unwrap_any_value(v) for v in value["arrayValue"].get("values", [])]
    if "kvlistValue" in value:
        return attrs_to_dict(value["kvlistValue"].get("values", []))
    return value


def attrs_to_dict(
    items: Optional[Sequence[Dict[str, Any]]],
    string_table: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    for entry in items or ():
        if not isinstance(entry, dict):
            continue
        key = entry.get("key")
        if key is None and string_table is not None and "keyStrindex" in entry:
            idx = int(entry.get("keyStrindex", 0))
            key = string_table[idx] if 0 <= idx < len(string_table) else f"<bad-key:{idx}>"
        if key is not None:
            out[str(key)] = unwrap_any_value(entry.get("value"))
    return out


def parse_span_kind(raw_kind: Any) -> str:
    return SPAN_KIND_MAP.get(raw_kind, str(raw_kind))


def parse_status_code(raw_status: Any) -> str:
    code = raw_status.get("code", 0) if isinstance(raw_status, dict) else raw_status
    return STATUS_CODE_MAP.get(code, str(code))


def parse_int_ns(raw: Any) -> int:
    return 0 if raw is None or raw == "" else int(raw)


def is_valid_trace_id(value: str) -> bool:
    return bool(value) and bool(TRACE_ID_RE.match(value)) and value.lower() != ZERO_TRACE_ID


def is_valid_span_id(value: str) -> bool:
    return bool(value) and bool(SPAN_ID_RE.match(value)) and value.lower() != ZERO_SPAN_ID


def service_join_key(resource: Dict[str, Any]) -> Tuple[str, str, str]:
    env = str(resource.get("deployment.environment.name") or resource.get("deployment.environment") or "")
    return (env, str(resource.get("service.namespace") or ""), str(resource.get("service.name") or ""))


def load_json_or_ndjson(path: Path) -> List[Dict[str, Any]]:
    text = path.read_text(encoding="utf-8").strip()
    if not text:
        return []
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        docs: List[Dict[str, Any]] = []
        for lineno, line in enumerate(text.splitlines(), start=1):
            stripped = line.strip()
            if not stripped:
                continue
            try:
                obj = json.loads(stripped)
            except json.JSONDecodeError as exc:
                raise ValueError(f"{path}:{lineno}: invalid JSON: {exc}") from exc
            if not isinstance(obj, dict):
                raise ValueError(f"{path}:{lineno}: expected JSON object")
            docs.append(obj)
        return docs
    if isinstance(parsed, dict):
        return [parsed]
    if isinstance(parsed, list) and all(isinstance(item, dict) for item in parsed):
        return parsed
    raise ValueError(f"{path}: expected JSON object or array of objects")


def expand_fixture_paths(paths: Sequence[Path]) -> List[Path]:
    expanded: List[Path] = []
    for path in paths:
        if not path.exists():
            raise FileNotFoundError(f"Fixture path not found: {path}")
        if path.is_dir():
            expanded.extend(
                c for c in sorted(path.iterdir())
                if c.is_file() and c.suffix.lower() in {".json", ".jsonl", ".ndjson"}
            )
        else:
            expanded.append(path)
    return expanded


def ingest_document(doc: Dict[str, Any], bundle: TelemetryBundle) -> None:
    bundle.raw_docs.append(doc)
    for res_spans in doc.get("resourceSpans", []):
        res_attrs = attrs_to_dict(res_spans.get("resource", {}).get("attributes"))
        for scope_spans in res_spans.get("scopeSpans", []):
            scope = scope_spans.get("scope", {})
            for span in scope_spans.get("spans", []):
                bundle.spans.append(SpanRecord(
                    trace_id=str(span.get("traceId", "")),
                    span_id=str(span.get("spanId", "")),
                    parent_span_id=str(span.get("parentSpanId", "")),
                    name=str(span.get("name", "")),
                    kind=parse_span_kind(span.get("kind", 0)),
                    start_ns=parse_int_ns(span.get("startTimeUnixNano")),
                    end_ns=parse_int_ns(span.get("endTimeUnixNano")),
                    status=parse_status_code(span.get("status")),
                    resource=res_attrs, scope=scope,
                    attributes=attrs_to_dict(span.get("attributes")),
                    events=list(span.get("events", [])), raw=span,
                ))
    for res_logs in doc.get("resourceLogs", []):
        res_attrs = attrs_to_dict(res_logs.get("resource", {}).get("attributes"))
        for scope_logs in res_logs.get("scopeLogs", []):
            scope = scope_logs.get("scope", {})
            for rec in scope_logs.get("logRecords", []):
                bundle.logs.append(LogRecord(
                    trace_id=str(rec.get("traceId", "")),
                    span_id=str(rec.get("spanId", "")),
                    time_ns=parse_int_ns(rec.get("timeUnixNano") or rec.get("observedTimeUnixNano")),
                    severity=str(rec.get("severityText") or rec.get("severityNumber") or ""),
                    body=unwrap_any_value(rec.get("body")),
                    resource=res_attrs, scope=scope,
                    attributes=attrs_to_dict(rec.get("attributes")), raw=rec,
                ))
    for res_metrics in doc.get("resourceMetrics", []):
        res_attrs = attrs_to_dict(res_metrics.get("resource", {}).get("attributes"))
        for scope_metrics in res_metrics.get("scopeMetrics", []):
            scope = scope_metrics.get("scope", {})
            for metric in scope_metrics.get("metrics", []):
                for kind in ("histogram", "exponentialHistogram", "sum", "gauge", "summary"):
                    if kind in metric and isinstance(metric[kind], dict):
                        bundle.metrics.append(MetricRecord(
                            name=str(metric.get("name", "")), unit=str(metric.get("unit", "")),
                            kind=kind, resource=res_attrs, scope=scope,
                            data_points=list(metric[kind].get("dataPoints", [])), raw=metric,
                        ))
                        break
    if doc.get("resourceProfiles"):
        bundle.profile_batches.append({
            "dictionary": doc.get("dictionary", {}),
            "resourceProfiles": doc.get("resourceProfiles", []),
        })


def load_bundle_from_docs(docs: Sequence[Dict[str, Any]]) -> TelemetryBundle:
    bundle = TelemetryBundle()
    for doc in docs:
        ingest_document(doc, bundle)
    return bundle


def check_trace_parentage(bundle: TelemetryBundle, clock_skew_ns: int) -> CheckResult:
    result = CheckResult("trace_parentage")
    traces: Dict[str, List[SpanRecord]] = defaultdict(list)
    for span in bundle.spans:
        traces[span.trace_id.lower()].append(span)

    observed_edges: Set[Tuple[str, str]] = set()
    root_count = 0
    for tid, spans in sorted(traces.items()):
        by_id: Dict[str, SpanRecord] = {}
        for span in spans:
            sid = span.span_id.lower()
            if sid in by_id:
                result.fail(f"trace {tid}: duplicate spanId {sid}")
            by_id[sid] = span
            if span.end_ns < span.start_ns:
                result.fail(f"trace {tid} span {sid} ({span.name}): endTimeUnixNano < startTimeUnixNano")

        roots: List[SpanRecord] = []
        for span in spans:
            sid, pid = span.span_id.lower(), span.parent_span_id.lower()
            if not pid:
                roots.append(span)
                continue
            if not is_valid_span_id(pid):
                result.fail(f"trace {tid} span {sid}: invalid parentSpanId {span.parent_span_id!r}")
                continue
            if pid == sid:
                result.fail(f"trace {tid} span {sid}: self-parented span")
                continue
            parent = by_id.get(pid)
            if parent is None:
                result.fail(f"trace {tid} span {sid} ({span.name}): orphan parentSpanId {pid}")
                continue
            if span.start_ns + clock_skew_ns < parent.start_ns:
                result.fail(f"trace {tid} span {sid} ({span.name}): started before parent {pid}")
            p_tenant = parent.resource.get("tenant.id") or parent.resource.get("aether.tenant")
            c_tenant = span.resource.get("tenant.id") or span.resource.get("aether.tenant")
            if p_tenant and c_tenant and p_tenant != c_tenant:
                result.fail(f"trace {tid} span {sid}: cross-tenant parent link ({p_tenant} -> {c_tenant})")
            p_svc, c_svc = str(parent.resource.get("service.name", "")), str(span.resource.get("service.name", ""))
            if p_svc and c_svc and p_svc != c_svc:
                observed_edges.add((p_svc, c_svc))

        for span in spans:
            seen: Set[str] = set()
            cursor: Optional[SpanRecord] = span
            while cursor is not None:
                cid = cursor.span_id.lower()
                if cid in seen:
                    result.fail(f"trace {tid}: parent cycle involving span {cid}")
                    break
                seen.add(cid)
                pid = cursor.parent_span_id.lower()
                cursor = by_id.get(pid) if pid else None

        root_count += len(roots)
        if len(roots) == 0:
            result.fail(f"trace {tid}: no root span found")
        elif len(roots) > 1:
            result.fail(f"trace {tid}: multiple root spans ({len(roots)}) sharing one traceId")

    result.metrics = {
        "traces": len(traces), "spans": len(bundle.spans), "roots": root_count,
        "observed_service_edges": [f"{src}->{dst}" for src, dst in sorted(observed_edges)],
    }
    return result


def is_http_span(span: SpanRecord) -> bool:
    return any(
        k in span.attributes for k in (
            "http.request.method", "http.method", "http.route",
            "http.response.status_code", "http.status_code", "url.path", "http.target",
        )
    )


def http_signature(span: SpanRecord) -> Tuple[str, str]:
    a = span.attributes
    method = str(a.get("http.request.method") or a.get("http.method") or "").upper()
    route = str(a.get("http.route") or a.get("url.path") or a.get("http.target") or span.name)
    return (method, route)


def intervals_overlap(a_start: int, a_end: int, b_start: int, b_end: int) -> bool:
    return a_start <= b_end and b_start <= a_end


def check_http_duplicates(bundle: TelemetryBundle) -> CheckResult:
    result = CheckResult("http_duplicate_detection")
    http_spans = [s for s in bundle.spans if is_http_span(s) and s.kind in {"SERVER", "CLIENT"}]
    by_group: Dict[Tuple[str, Tuple[str, str, str], str], List[SpanRecord]] = defaultdict(list)
    spans_by_trace: Dict[str, Dict[str, SpanRecord]] = defaultdict(dict)
    for span in bundle.spans:
        spans_by_trace[span.trace_id.lower()][span.span_id.lower()] = span
    for span in http_spans:
        by_group[(span.trace_id.lower(), service_join_key(span.resource), span.kind)].append(span)

    def is_ancestor(tmap: Dict[str, SpanRecord], anc: str, desc: SpanRecord) -> bool:
        seen, pid = set(), desc.parent_span_id.lower()
        while pid and pid not in seen:
            if pid == anc:
                return True
            seen.add(pid)
            parent = tmap.get(pid)
            pid = parent.parent_span_id.lower() if parent else ""
        return False

    duplicates = 0
    for (tid, svc_key, kind), group in sorted(by_group.items()):
        if len(group) < 2:
            continue
        tmap = spans_by_trace[tid]
        ordered = sorted(group, key=lambda s: (s.start_ns, s.span_id))
        for i, first in enumerate(ordered):
            for second in ordered[i + 1 :]:
                sig_a, sig_b = http_signature(first), http_signature(second)
                same_parent = first.parent_span_id.lower() == second.parent_span_id.lower()
                nested = is_ancestor(tmap, first.span_id.lower(), second) or is_ancestor(tmap, second.span_id.lower(), first)
                overlapping = intervals_overlap(first.start_ns, first.end_ns, second.start_ns, second.end_ns)
                diff_scopes = bool(first.scope.get("name")) and bool(second.scope.get("name")) and first.scope.get("name") != second.scope.get("name")

                if kind == "SERVER" and (
                    same_parent or nested or (overlapping and (sig_a == sig_b or (sig_a[0] == sig_b[0] and diff_scopes)))
                ):
                    duplicates += 1
                    result.fail(
                        f"trace {tid} service {svc_key[2]}: duplicate HTTP SERVER spans "
                        f"{first.span_id} ({first.scope.get('name', '')}) and "
                        f"{second.span_id} ({second.scope.get('name', '')}) for {sig_a}"
                    )
                elif kind == "CLIENT" and sig_a == sig_b and overlapping and (same_parent or nested):
                    duplicates += 1
                    result.fail(
                        f"trace {tid} service {svc_key[2]}: duplicate overlapping HTTP CLIENT spans "
                        f"{first.span_id} and {second.span_id} for {sig_a}"
                    )

    result.metrics = {"http_spans_checked": len(http_spans), "duplicate_pairs": duplicates}
    return result


def is_non_request_log(record: LogRecord) -> bool:
    svc = str(record.resource.get("service.name", "")).lower()
    kind = str(
        record.attributes.get("aether.log.kind")
        or record.attributes.get("log.category")
        or record.attributes.get("log.source")
        or ""
    ).lower()
    return svc in NON_REQUEST_LOG_SERVICES or kind in NON_REQUEST_LOG_KINDS


def check_trace_log_ids(bundle: TelemetryBundle) -> CheckResult:
    result = CheckResult("trace_and_log_ids")
    span_index: Dict[Tuple[str, str], SpanRecord] = {}
    traces_present: Set[str] = set()
    server_services: Set[str] = set()
    invalid_span_ids = 0

    for span in bundle.spans:
        if not is_valid_trace_id(span.trace_id):
            invalid_span_ids += 1
            result.fail(f"span {span.name!r}: invalid traceId {span.trace_id!r}")
        if not is_valid_span_id(span.span_id):
            invalid_span_ids += 1
            result.fail(f"span {span.name!r}: invalid spanId {span.span_id!r}")
        if span.parent_span_id and not is_valid_span_id(span.parent_span_id):
            invalid_span_ids += 1
            result.fail(f"span {span.name!r}: invalid parentSpanId {span.parent_span_id!r}")
        if is_valid_trace_id(span.trace_id) and is_valid_span_id(span.span_id):
            tid, sid = span.trace_id.lower(), span.span_id.lower()
            traces_present.add(tid)
            span_index[(tid, sid)] = span
            if span.kind == "SERVER" and span.resource.get("service.name"):
                server_services.add(str(span.resource["service.name"]))

    req_total = req_linked = non_req_total = non_req_linked = invalid_log_ids = unmatched = 0
    for idx, log in enumerate(bundle.logs):
        non_req = is_non_request_log(log)
        is_req = not non_req and (
            str(log.attributes.get("aether.log.kind") or log.attributes.get("log.category") or "").lower() == "request"
            or any(k in log.attributes for k in ("http.request.method", "http.method", "http.route", "http.response.status_code"))
            or str(log.resource.get("service.name", "")) in server_services
        )
        non_req_total += int(non_req)
        req_total += int(is_req)

        if log.span_id and not log.trace_id:
            invalid_log_ids += 1
            result.fail(f"log[{idx}]: spanId {log.span_id!r} present without traceId")
            continue
        if not log.trace_id:
            if is_req:
                result.fail(f"log[{idx}] ({log.resource.get('service.name', 'unknown')}): application request log missing traceId")
            continue
        if not is_valid_trace_id(log.trace_id):
            invalid_log_ids += 1
            result.fail(f"log[{idx}]: invalid traceId {log.trace_id!r}")
            continue
        if log.span_id and not is_valid_span_id(log.span_id):
            invalid_log_ids += 1
            result.fail(f"log[{idx}]: invalid spanId {log.span_id!r}")
            continue
        tid = log.trace_id.lower()
        if tid not in traces_present:
            unmatched += 1
            result.fail(f"log[{idx}]: traceId {tid} not found in stored traces")
            continue
        if log.span_id:
            sid = log.span_id.lower()
            span = span_index.get((tid, sid))
            if span is None:
                unmatched += 1
                result.fail(f"log[{idx}]: spanId {sid} not found in trace {tid}")
                continue
            if log.resource.get("service.name") and span.resource.get("service.name") and log.resource["service.name"] != span.resource["service.name"]:
                result.fail(f"log[{idx}]: service {log.resource['service.name']!r} does not match linked span service {span.resource['service.name']!r}")
            l_ten = log.resource.get("tenant.id") or log.resource.get("aether.tenant")
            s_ten = span.resource.get("tenant.id") or span.resource.get("aether.tenant")
            if l_ten and s_ten and l_ten != s_ten:
                result.fail(f"log[{idx}]: tenant {l_ten!r} does not match linked span tenant {s_ten!r}")

        non_req_linked += int(non_req)
        req_linked += int(is_req)

    result.metrics = {
        "spans_checked": len(bundle.spans), "invalid_span_ids": invalid_span_ids,
        "logs_checked": len(bundle.logs), "request_logs_total": req_total,
        "request_logs_linked": req_linked, "non_request_logs_total": non_req_total,
        "non_request_logs_linked": non_req_linked, "invalid_log_ids": invalid_log_ids,
        "unmatched_log_links": unmatched,
    }
    return result


def check_metric_exemplars(
    bundle: TelemetryBundle, exemplar_window_ns: int, allow_aged_out: bool,
) -> CheckResult:
    result = CheckResult("metric_exemplar_lookup")
    traces_bounds: Dict[str, Tuple[int, int]] = {}
    span_index: Dict[Tuple[str, str], SpanRecord] = {}
    min_trace_ns: Optional[int] = None

    for span in bundle.spans:
        if not (is_valid_trace_id(span.trace_id) and is_valid_span_id(span.span_id)):
            continue
        tid, sid = span.trace_id.lower(), span.span_id.lower()
        span_index[(tid, sid)] = span
        lo, hi = traces_bounds.get(tid, (span.start_ns, span.end_ns))
        traces_bounds[tid] = (min(lo, span.start_ns), max(hi, span.end_ns))
        min_trace_ns = span.start_ns if min_trace_ns is None else min(min_trace_ns, span.start_ns)

    counts = {
        "total_exemplars": 0, "matched": 0, "aged_out": 0,
        "unmatched": 0, "invalid": 0, "missing": 0, "forbidden_dimensions": 0,
    }
    for metric in bundle.metrics:
        for dp_idx, dp in enumerate(metric.data_points):
            for key in sorted(attrs_to_dict(dp.get("attributes"))):
                if key in FORBIDDEN_METRIC_DIMENSIONS:
                    counts["forbidden_dimensions"] += 1
                    result.fail(f"metric {metric.name!r} dp[{dp_idx}]: forbidden high-cardinality dimension {key!r}")
            for ex_idx, ex in enumerate(dp.get("exemplars", [])):
                counts["total_exemplars"] += 1
                raw_tid, raw_sid = str(ex.get("traceId", "")), str(ex.get("spanId", ""))
                ex_ns = parse_int_ns(ex.get("timeUnixNano"))
                if not raw_tid:
                    counts["missing"] += 1
                    result.fail(f"metric {metric.name!r} exemplar[{ex_idx}]: missing traceId")
                    continue
                if not is_valid_trace_id(raw_tid) or (raw_sid and not is_valid_span_id(raw_sid)) or ex_ns <= 0:
                    counts["invalid"] += 1
                    result.fail(f"metric {metric.name!r} exemplar[{ex_idx}]: invalid exemplar traceId/spanId/timeUnixNano")
                    continue
                tid, sid = raw_tid.lower(), raw_sid.lower()
                if tid not in traces_bounds:
                    if min_trace_ns is not None and ex_ns < min_trace_ns - exemplar_window_ns:
                        counts["aged_out"] += 1
                        msg = f"metric {metric.name!r} exemplar[{ex_idx}]: aged-out traceId {tid} (exemplar timestamp precedes trace window)"
                        (result.warn if allow_aged_out else result.fail)(msg)
                    else:
                        counts["unmatched"] += 1
                        result.fail(f"metric {metric.name!r} exemplar[{ex_idx}]: unmatched traceId {tid}")
                    continue
                if sid and (tid, sid) not in span_index:
                    counts["unmatched"] += 1
                    result.fail(f"metric {metric.name!r} exemplar[{ex_idx}]: spanId {sid} not found in trace {tid}")
                    continue
                t_lo, t_hi = traces_bounds[tid]
                if not (t_lo - exemplar_window_ns <= ex_ns <= t_hi + exemplar_window_ns):
                    counts["unmatched"] += 1
                    result.fail(f"metric {metric.name!r} exemplar[{ex_idx}]: exemplar timestamp outside trace {tid} lookup window")
                    continue
                counts["matched"] += 1

    result.metrics = counts
    return result


def _resolve_profile_attrs(
    indices: Sequence[int], attr_table: Sequence[Dict[str, Any]], strings: Sequence[str],
) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    for raw_idx in indices:
        idx = int(raw_idx)
        if 0 <= idx < len(attr_table):
            out.update(attrs_to_dict([attr_table[idx]], string_table=strings))
    return out


def _extract_stack_functions(sample: Dict[str, Any], dictionary: Dict[str, Any]) -> List[str]:
    strings, stacks = dictionary.get("stringTable", []), dictionary.get("stackTable", [])
    locs, funcs = dictionary.get("locationTable", []), dictionary.get("functionTable", [])
    stack_idx = int(sample.get("stackIndex", 0))
    if not (0 <= stack_idx < len(stacks)):
        return []
    names: List[str] = []
    for loc_idx in stacks[stack_idx].get("locationIndices", []):
        if 0 <= loc_idx < len(locs):
            for line in locs[loc_idx].get("lines", []):
                fn_idx = int(line.get("functionIndex", 0))
                if 0 <= fn_idx < len(funcs):
                    name_idx = int(funcs[fn_idx].get("nameStrindex", 0))
                    if 0 <= name_idx < len(strings) and strings[name_idx]:
                        names.append(strings[name_idx])
    return names


def _sample_cpu_ns(profile: Dict[str, Any], sample: Dict[str, Any], strings: Sequence[str]) -> Tuple[int, str]:
    str_at = lambda i: strings[int(i or 0)] if 0 <= int(i or 0) < len(strings) else ""
    st, pt = profile.get("sampleType", {}), profile.get("periodType", {})
    sample_kind = (str_at(st.get("typeStrindex", 0)), str_at(st.get("unitStrindex", 0)))
    period_kind = (str_at(pt.get("typeStrindex", 0)), str_at(pt.get("unitStrindex", 0)))
    period = parse_int_ns(profile.get("period"))
    values = [int(v) for v in sample.get("values", [])]
    timestamps = [parse_int_ns(t) for t in sample.get("timestampsUnixNano", [])]

    if sample_kind == ("cpu", "nanoseconds") and values:
        return sum(values), "pprof_cpu_ns"
    if sample_kind == ("samples", "count") and period_kind == ("cpu", "nanoseconds") and not values and timestamps and period > 0:
        return len(timestamps) * period, "ebpf_timestamp_period"
    if values and sample_kind[1] == "nanoseconds":
        return sum(values), "values_ns"
    return 0, "unsupported_or_empty"


def _is_host_or_hypervisor(attrs: Dict[str, Any], frames: Sequence[str]) -> Tuple[bool, bool]:
    proc = str(attrs.get("process.executable.name", "")).lower()
    wkind = str(attrs.get("aether.workload.kind", "")).lower()
    is_hyp = proc in HYPERVISOR_PROCS or wkind == "hypervisor" or any(
        "kvm_" in f or "qemu_" in f or "vcpu_run" in f for f in frames
    )
    is_host = is_hyp or wkind == "host" or (
        not attrs.get("container.id") and not attrs.get("k8s.pod.uid") and bool(attrs.get("k8s.node.name") or attrs.get("host.name"))
    )
    return is_host, is_hyp


def _match_approx_spans(
    spans: Sequence[SpanRecord], attrs: Dict[str, Any], win_lo: int, win_hi: int, skew_ns: int,
) -> List[SpanRecord]:
    p_cid, p_uid = attrs.get("container.id"), attrs.get("k8s.pod.uid")
    p_svc, p_node = attrs.get("service.name"), attrs.get("k8s.node.name")
    matched: List[SpanRecord] = []
    for span in spans:
        if win_lo and not intervals_overlap(win_lo, win_hi, span.start_ns - skew_ns, span.end_ns + skew_ns):
            continue
        s_cid, s_uid = span.resource.get("container.id"), span.resource.get("k8s.pod.uid")
        if (p_cid and s_cid and p_cid == s_cid) or (not (p_cid and s_cid) and p_uid and s_uid and p_uid == s_uid):
            matched.append(span)
        elif not (p_cid and s_cid) and not (p_uid and s_uid) and p_svc and p_node:
            if p_svc == span.resource.get("service.name") and p_node == span.resource.get("k8s.node.name"):
                matched.append(span)
    return matched


def check_profile_correlation(bundle: TelemetryBundle, clock_skew_ns: int) -> CheckResult:
    result = CheckResult("profile_span_correlation")
    span_index: Dict[Tuple[str, str], SpanRecord] = {}
    traces_bounds: Dict[str, Tuple[int, int]] = {}
    for span in bundle.spans:
        if is_valid_trace_id(span.trace_id) and is_valid_span_id(span.span_id):
            tid, sid = span.trace_id.lower(), span.span_id.lower()
            span_index[(tid, sid)] = span
            lo, hi = traces_bounds.get(tid, (span.start_ns, span.end_ns))
            traces_bounds[tid] = (min(lo, span.start_ns), max(hi, span.end_ns))

    ev_counts = {"exact_span": 0, "same_trace": 0, "workload_time_approx": 0, "host_process": 0, "unmatched": 0}
    cpu_by_ev = {k: 0 for k in ev_counts}
    fmt_counts: Dict[str, int] = defaultdict(int)
    span_ev: Dict[Tuple[str, str], Set[str]] = defaultdict(set)

    def record(kind: str, cpu_ns: int) -> None:
        ev_counts[kind] += 1
        cpu_by_ev[kind] += cpu_ns

    for b_idx, batch in enumerate(bundle.profile_batches):
        dictionary = batch.get("dictionary", {})
        strings = dictionary.get("stringTable", [])
        link_table = dictionary.get("linkTable", [])
        attr_table = dictionary.get("attributeTable", [])

        for res_prof in batch.get("resourceProfiles", []):
            res_attrs = attrs_to_dict(res_prof.get("resource", {}).get("attributes"), string_table=strings)
            for scope_prof in res_prof.get("scopeProfiles", []):
                for p_idx, profile in enumerate(scope_prof.get("profiles", [])):
                    p_start = parse_int_ns(profile.get("timeUnixNano") or profile.get("timeNanos"))
                    p_end = p_start + parse_int_ns(profile.get("durationUnixNano") or profile.get("durationNanos")) if p_start else 0
                    p_attrs = _resolve_profile_attrs(profile.get("attributeIndices", []), attr_table, strings)

                    for s_idx, sample in enumerate(profile.get("samples", [])):
                        tag = f"profile[{b_idx}.{p_idx}] sample[{s_idx}]"
                        s_attrs = {**res_attrs, **p_attrs, **_resolve_profile_attrs(sample.get("attributeIndices", []), attr_table, strings)}
                        frames = _extract_stack_functions(sample, dictionary)
                        cpu_ns, fmt = _sample_cpu_ns(profile, sample, strings)
                        fmt_counts[fmt] += 1
                        if cpu_ns <= 0:
                            result.fail(f"{tag}: zero or invalid CPU measurement ({fmt})")

                        s_ts = [parse_int_ns(t) for t in sample.get("timestampsUnixNano", [])]
                        win_lo, win_hi = (min(s_ts), max(s_ts)) if s_ts else (p_start, p_end)
                        claimed = str(s_attrs.get("profile.correlation.kind") or s_attrs.get("aether.profile.match") or "").lower()
                        is_host, is_hyp = _is_host_or_hypervisor(s_attrs, frames)

                        raw_tid, raw_sid = str(sample.get("traceId", "")), str(sample.get("spanId", ""))
                        if "linkIndex" in sample:
                            lidx = int(sample.get("linkIndex", 0))
                            if not (0 <= lidx < len(link_table)):
                                result.fail(f"{tag}: linkIndex {lidx} out of bounds")
                                continue
                            l_tid, l_sid = str(link_table[lidx].get("traceId", "")), str(link_table[lidx].get("spanId", ""))
                            if (raw_tid and l_tid and raw_tid.lower() != l_tid.lower()) or (
                                raw_sid and l_sid and raw_sid.lower() != l_sid.lower()
                            ):
                                result.fail(f"{tag}: sample traceId/spanId conflicts with linkTable[{lidx}]")
                                continue
                            # A complete link must carry its own trace ID. Never join
                            # independent half-links into a fabricated exact match.
                            if (raw_sid and not raw_tid) or (l_sid and not l_tid):
                                result.fail(f"{tag}: spanId without traceId")
                                continue
                            if l_sid or not raw_tid:
                                raw_tid, raw_sid = l_tid, l_sid

                        if raw_tid or raw_sid:
                            if not is_valid_trace_id(raw_tid) or (raw_sid and not is_valid_span_id(raw_sid)):
                                result.fail(f"{tag}: invalid link traceId/spanId ({raw_tid!r}, {raw_sid!r})")
                                continue
                            tid, sid = raw_tid.lower(), raw_sid.lower()
                            if sid:
                                span = span_index.get((tid, sid))
                                if span is None:
                                    result.fail(f"{tag}: linked span ({tid}, {sid}) not found")
                                    continue
                                if is_hyp and (span.resource.get("container.id") or span.resource.get("k8s.pod.uid")):
                                    result.fail(f"{tag}: hypervisor stack linked to container/guest span {sid}")
                                    continue
                                bad_id = False
                                for id_key in ("container.id", "k8s.pod.uid", "service.name", "k8s.node.name", "tenant.id", "aether.tenant"):
                                    if s_attrs.get(id_key) and span.resource.get(id_key) and s_attrs[id_key] != span.resource[id_key]:
                                        result.fail(f"{tag}: exact link {id_key} mismatch ({s_attrs[id_key]!r} != span {span.resource[id_key]!r})")
                                        bad_id = True
                                if bad_id:
                                    continue
                                if s_ts and any(t < span.start_ns - clock_skew_ns or t > span.end_ns + clock_skew_ns for t in s_ts):
                                    result.fail(f"{tag}: stale or cross-request span link to {sid}")
                                    continue
                                if not s_ts and win_lo and not intervals_overlap(win_lo, win_hi, span.start_ns - clock_skew_ns, span.end_ns + clock_skew_ns):
                                    result.fail(f"{tag}: stale or cross-request span link to {sid}")
                                    continue
                                record("exact_span", cpu_ns)
                                span_ev[(tid, sid)].add("exact_span")
                                continue

                            if tid not in traces_bounds:
                                result.fail(f"{tag}: linked traceId {tid} not found")
                                continue
                            if claimed in {"exact", "exact_span"}:
                                result.fail(f"{tag}: trace-only match labeled as exact_span")
                                continue
                            if is_hyp:
                                result.fail(f"{tag}: hypervisor stack linked to trace {tid}")
                                continue
                            t_lo, t_hi = traces_bounds[tid]
                            if win_lo and not intervals_overlap(win_lo, win_hi, t_lo - clock_skew_ns, t_hi + clock_skew_ns):
                                result.fail(f"{tag}: stale trace link to {tid}")
                                continue
                            record("same_trace", cpu_ns)
                            continue

                        if claimed in {"exact", "exact_span"}:
                            result.fail(f"{tag}: unlinked/approximate sample labeled as exact")
                            continue
                        if is_hyp and (s_attrs.get("k8s.pod.uid") or s_attrs.get("container.id")):
                            result.fail(f"{tag}: hypervisor stack misattributed to guest pod/container")
                            continue
                        if is_host:
                            if s_attrs.get("k8s.pod.uid"):
                                result.fail(f"{tag}: host process misattributed to pod {s_attrs['k8s.pod.uid']!r}")
                                continue
                            record("host_process", cpu_ns)
                            continue
                        approx = _match_approx_spans(bundle.spans, s_attrs, win_lo, win_hi, clock_skew_ns)
                        if approx:
                            record("workload_time_approx", cpu_ns)
                            for sp in approx:
                                span_ev[(sp.trace_id.lower(), sp.span_id.lower())].add("workload_time_approx")
                        else:
                            record("unmatched", cpu_ns)

    result.metrics = {
        "samples_by_evidence": ev_counts,
        "cpu_ns_by_evidence": cpu_by_ev,
        "sample_formats": dict(sorted(fmt_counts.items())),
        "spans_with_exact_profile": sum(1 for k in span_ev.values() if "exact_span" in k),
        "spans_with_approx_profile_only": sum(1 for k in span_ev.values() if "exact_span" not in k and "workload_time_approx" in k),
        "spans_with_no_sample": sum(1 for s in bundle.spans if (s.trace_id.lower(), s.span_id.lower()) not in span_ev),
    }
    return result


def _profile_has_sample_container_id(res_prof: Dict[str, Any], dictionary: Dict[str, Any]) -> bool:
    strings, attr_table = dictionary.get("stringTable", []), dictionary.get("attributeTable", [])
    saw = False
    for scope_prof in res_prof.get("scopeProfiles", []):
        for profile in scope_prof.get("profiles", []):
            p_attrs = _resolve_profile_attrs(profile.get("attributeIndices", []), attr_table, strings)
            for sample in profile.get("samples", []):
                saw = True
                s_attrs = _resolve_profile_attrs(sample.get("attributeIndices", []), attr_table, strings)
                if not (p_attrs.get("container.id") or s_attrs.get("container.id")):
                    return False
    return saw


def check_identity(bundle: TelemetryBundle) -> CheckResult:
    result = CheckResult("identity_validation")
    counters = {
        "resources_checked": 0, "resources_complete": 0,
        "missing_pod_uid": 0, "unknown_service": 0, "fallback_service_name": 0,
    }
    seen: Set[Tuple[str, bool, Tuple[Tuple[str, str], ...]]] = set()

    def inspect(signal: str, idx: int, res: Dict[str, Any], req_ver: bool = False, is_prof: bool = False, sample_cid: bool = False) -> None:
        sig = (signal, sample_cid, tuple(sorted((k, repr(v)) for k, v in res.items())))
        if sig in seen:
            return
        seen.add(sig)
        counters["resources_checked"] += 1
        had_err = False

        def fail(msg: str) -> None:
            nonlocal had_err
            had_err = True
            result.fail(f"{signal}[{idx}]: {msg}")

        svc = str(res.get("service.name") or "")
        ns = str(res.get("service.namespace") or "")
        env = str(res.get("deployment.environment.name") or res.get("deployment.environment") or "")
        if not svc or svc == "unknown_service" or svc.startswith("unknown_service:"):
            counters["unknown_service"] += 1
            fail(f"invalid or unknown service.name {svc!r}")
        elif "/" in svc:
            counters["fallback_service_name"] += 1
            fail(f"service.name {svc!r} uses disallowed slash/fallback naming")
        if not ns:
            fail(f"service {svc or '?'} missing service.namespace")
        if not env:
            fail(f"service {svc or '?'} missing deployment.environment.name")
        if req_ver:
            if not res.get("service.version"):
                fail(f"service {svc or '?'} missing service.version")
            if not res.get("service.instance.id"):
                fail(f"service {svc or '?'} missing service.instance.id")

        is_host = str(res.get("aether.workload.kind", "")).lower() in {"host", "hypervisor"}
        is_pod = any(k in res for k in K8S_POD_INDICATOR_KEYS)
        if is_host:
            if not (res.get("host.name") or res.get("k8s.node.name")):
                fail(f"host process {svc or '?'} missing host.name or k8s.node.name")
            if res.get("k8s.pod.uid"):
                fail(f"host process {svc or '?'} must not carry k8s.pod.uid ({res['k8s.pod.uid']!r})")
        elif is_pod:
            for req in ("k8s.cluster.name", "k8s.namespace.name", "k8s.node.name", "k8s.pod.uid"):
                if not res.get(req):
                    if req == "k8s.pod.uid":
                        counters["missing_pod_uid"] += 1
                    fail(f"k8s pod resource {svc or '?'} missing {req}")
            workload = next((str(res[k]) for k in WORKLOAD_ATTR_KEYS if res.get(k)), "")
            if not workload:
                fail(f"k8s pod resource {svc or '?'} missing stable workload name")
            pod_name = str(res.get("k8s.pod.name") or "")
            if pod_name and svc == pod_name and workload and pod_name != workload:
                counters["fallback_service_name"] += 1
                fail(f"service.name {svc!r} falls back to pod name instead of stable workload")
            if is_prof and not (res.get("container.id") or sample_cid):
                fail(f"containerized profile resource {svc or '?'} missing container.id")
        elif not (res.get("host.name") or res.get("host.id") or res.get("k8s.node.name")):
            fail(f"non-k8s resource {svc or '?'} missing host.name / host.id / k8s.node.name")

        tenant = res.get("tenant.id") if "tenant.id" in res else res.get("aether.tenant")
        if tenant is not None and str(tenant).strip().lower() in {"", "unknown"}:
            fail(f"resource {svc or '?'} has invalid tenant identity {tenant!r}")
        if not had_err:
            counters["resources_complete"] += 1

    for i, sp in enumerate(bundle.spans):
        inspect("span", i, sp.resource, req_ver=True)
    for i, lg in enumerate(bundle.logs):
        inspect("log", i, lg.resource)
    for i, mt in enumerate(bundle.metrics):
        inspect("metric", i, mt.resource)
    for b_idx, batch in enumerate(bundle.profile_batches):
        dictionary = batch.get("dictionary", {})
        strings = dictionary.get("stringTable", [])
        for r_idx, rp in enumerate(batch.get("resourceProfiles", [])):
            res_attrs = attrs_to_dict(rp.get("resource", {}).get("attributes"), string_table=strings)
            inspect("profile", b_idx * 1000 + r_idx, res_attrs, is_prof=True, sample_cid=_profile_has_sample_container_id(rp, dictionary))

    result.metrics = counters
    return result


def _is_redacted(val: Any) -> bool:
    return val is None or str(val).strip().lower() in {"", *REDACTED_PLACEHOLDERS}


def check_redaction(bundle: TelemetryBundle, markers: Sequence[str]) -> CheckResult:
    result = CheckResult("redaction_of_test_markers")
    counts = {"marker_leaks": 0, "sensitive_attr_leaks": 0, "pattern_leaks": 0}

    def scan_str(path: str, text: str) -> None:
        for marker in markers:
            if marker and marker in text:
                counts["marker_leaks"] += 1
                result.fail(f"{path}: unredacted test marker {marker!r} leaked")
        for pat_name, pat in SECRET_VALUE_PATTERNS:
            m = pat.search(text)
            if m and (not m.lastindex or not _is_redacted(m.group(1))):
                counts["pattern_leaks"] += 1
                result.fail(f"{path}: sensitive {pat_name} pattern leaked")

    def scan_val(path: str, val: Any) -> None:
        if isinstance(val, str):
            scan_str(path, val)
        elif isinstance(val, dict):
            for k, v in val.items():
                scan_val(f"{path}.{k}", v)
        elif isinstance(val, list):
            for i, item in enumerate(val):
                scan_val(f"{path}[{i}]", item)

    def scan_attrs(prefix: str, attrs: Dict[str, Any]) -> None:
        for key, val in attrs.items():
            lk = key.lower()
            if (lk in SENSITIVE_ATTR_KEYS or lk.startswith(SENSITIVE_ATTR_PREFIXES)) and not _is_redacted(val):
                counts["sensitive_attr_leaks"] += 1
                result.fail(f"{prefix}.{key}: sensitive attribute present without redaction")
                continue
            scan_val(f"{prefix}.{key}", val)

    for i, sp in enumerate(bundle.spans):
        scan_attrs(f"span[{i}].resource", sp.resource)
        scan_str(f"span[{i}].name", sp.name)
        scan_attrs(f"span[{i}].attributes", sp.attributes)
        msg = sp.raw.get("status", {}).get("message", "")
        if msg:
            scan_str(f"span[{i}].status.message", str(msg))
        for ei, ev in enumerate(sp.events):
            scan_str(f"span[{i}].events[{ei}].name", str(ev.get("name", "")))
            scan_attrs(f"span[{i}].events[{ei}].attributes", attrs_to_dict(ev.get("attributes")))
    for i, lg in enumerate(bundle.logs):
        scan_attrs(f"log[{i}].resource", lg.resource)
        scan_val(f"log[{i}].body", lg.body)
        scan_attrs(f"log[{i}].attributes", lg.attributes)
    for i, mt in enumerate(bundle.metrics):
        scan_attrs(f"metric[{i}].resource", mt.resource)
        for di, dp in enumerate(mt.data_points):
            scan_attrs(f"metric[{i}].dp[{di}].attributes", attrs_to_dict(dp.get("attributes")))
            for xi, ex in enumerate(dp.get("exemplars", [])):
                scan_attrs(f"metric[{i}].dp[{di}].exemplar[{xi}]", attrs_to_dict(ex.get("filteredAttributes")))
    for bi, batch in enumerate(bundle.profile_batches):
        dictionary = batch.get("dictionary", {})
        strings = dictionary.get("stringTable", [])
        for si, text in enumerate(strings):
            if isinstance(text, str):
                scan_str(f"profile[{bi}].dictionary.stringTable[{si}]", text)
        scan_attrs(f"profile[{bi}].dictionary.attributeTable", attrs_to_dict(dictionary.get("attributeTable"), string_table=strings))
        for ri, rp in enumerate(batch.get("resourceProfiles", [])):
            scan_attrs(f"profile[{bi}].resource[{ri}]", attrs_to_dict(rp.get("resource", {}).get("attributes"), string_table=strings))

    result.metrics = counts
    return result


def evaluate_bundle(
    bundle: TelemetryBundle,
    *,
    markers: Sequence[str] = DEFAULT_REDACTION_MARKERS,
    clock_skew_ms: int = DEFAULT_CLOCK_SKEW_MS,
    exemplar_window_sec: int = DEFAULT_EXEMPLAR_WINDOW_SEC,
    allow_aged_out_exemplars: bool = False,
    require_all_signals: bool = False,
) -> Dict[str, Any]:
    skew_ns = clock_skew_ms * 1_000_000
    win_ns = exemplar_window_sec * 1_000_000_000
    present = {
        "traces": bool(bundle.spans), "logs": bool(bundle.logs),
        "metrics": bool(bundle.metrics), "profiles": bool(bundle.profile_batches),
    }
    missing = [sig for sig, ok in present.items() if not ok]
    checks = [
        check_trace_parentage(bundle, clock_skew_ns=skew_ns),
        check_http_duplicates(bundle),
        check_trace_log_ids(bundle),
        check_metric_exemplars(bundle, exemplar_window_ns=win_ns, allow_aged_out=allow_aged_out_exemplars),
        check_profile_correlation(bundle, clock_skew_ns=skew_ns),
        check_identity(bundle),
        check_redaction(bundle, markers=markers),
    ]
    if not any(present.values()) or (require_all_signals and missing):
        cov = CheckResult("signal_coverage")
        cov.fail("fixture contains no telemetry records" if not any(present.values()) else f"missing required signals: {', '.join(missing)}")
        cov.metrics = {"present": present}
        checks.insert(0, cov)

    return {
        "passed": all(c.passed for c in checks),
        "signals_present": present,
        "missing_signals": missing,
        "checks": {c.name: c.to_dict() for c in checks},
    }


def _det_id(seed: str, width: int) -> str:
    return hashlib.sha256(f"aether-otel-fixture:{seed}".encode("utf-8")).hexdigest()[:width]


def _kv(attrs: Dict[str, Any]) -> List[Dict[str, Any]]:
    out = []
    for k, v in attrs.items():
        if isinstance(v, bool):
            val: Dict[str, Any] = {"boolValue": v}
        elif isinstance(v, int):
            val = {"intValue": str(v)}
        elif isinstance(v, float):
            val = {"doubleValue": v}
        else:
            val = {"stringValue": str(v)}
        out.append({"key": k, "value": val})
    return out


def build_synthetic_fixture() -> Dict[str, Any]:
    """Build a deterministic offline OTLP fixture covering the Aether lifecycle."""
    base, ms = 1765580000_000_000_000, 1_000_000  # 2025-12-12T22:53:20Z
    t_pub, t_int, t_wait = _det_id("trace-public-ok", 32), _det_id("trace-internal-err", 32), _det_id("trace-wait-approx", 32)
    s_pub, s_home = _det_id("span-pub-caddy", 16), _det_id("span-home-caddy", 16)
    s_lute_srv, s_lute_cli, s_worker = _det_id("span-lute-srv", 16), _det_id("span-lute-cli", 16), _det_id("span-worker-job", 16)
    s_pop_cli, s_lute_err = _det_id("span-pop-cli", 16), _det_id("span-lute-err", 16)
    s_wait_srv, s_db_wait = _det_id("span-lute-wait-srv", 16), _det_id("span-lute-db-wait", 16)

    def span(tid: str, sid: str, name: str, kind: int, start_ms: int, end_ms: int,
             attrs: Dict[str, Any], parent: str = "", status: int = 1, msg: str = "",
             events: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
        s: Dict[str, Any] = {
            "traceId": tid, "spanId": sid, "name": name, "kind": kind,
            "startTimeUnixNano": str(base + start_ms * ms), "endTimeUnixNano": str(base + end_ms * ms),
            "status": {"code": status, **({"message": msg} if msg else {})},
            "attributes": _kv(attrs),
        }
        if parent:
            s["parentSpanId"] = parent
        if events:
            s["events"] = events
        return s

    def log(at_ms: int, sev: str, body: str, attrs: Dict[str, Any], tid: str = "", sid: str = "") -> Dict[str, Any]:
        rec: Dict[str, Any] = {
            "timeUnixNano": str(base + at_ms * ms), "severityText": sev,
            "body": {"stringValue": body}, "attributes": _kv(attrs),
        }
        if tid:
            rec["traceId"] = tid
        if sid:
            rec["spanId"] = sid
        return rec

    res_pub = {"service.name": "public-caddy", "service.namespace": "edge", "deployment.environment.name": "prod",
               "service.version": "2.10.0-aether1", "service.instance.id": "public-caddy-01", "host.name": "public-gateway-1"}
    res_home = {"service.name": "home-caddy", "service.namespace": "edge", "deployment.environment.name": "prod",
                "service.version": "2.10.0-aether1", "service.instance.id": "home-caddy-01", "host.name": "home-gateway-1"}
    res_lute = {"service.name": "lute-core", "service.namespace": "lute", "deployment.environment.name": "prod",
                "service.version": "0.9.4+g1a2b3c4", "service.instance.id": "lute-core-6d9f4b7c9-x7k2p",
                "k8s.cluster.name": "aether-k8s", "k8s.namespace.name": "siren", "k8s.node.name": "talos-mouse",
                "k8s.deployment.name": "lute-core", "k8s.pod.name": "lute-core-6d9f4b7c9-x7k2p",
                "k8s.pod.uid": "8f2b1c40-9e7d-4a12-b013-91f28c640001",
                "container.id": "cri-containerd-lute00000000000000000000000000000000000000000001", "tenant.id": "siren-main"}
    res_worker = {**res_lute, "service.name": "lute-worker", "service.instance.id": "lute-worker-5f4c8d7b2-m9q4r",
                  "k8s.node.name": "talos-owl", "k8s.deployment.name": "lute-worker",
                  "k8s.pod.name": "lute-worker-5f4c8d7b2-m9q4r", "k8s.pod.uid": "8f2b1c40-9e7d-4a12-b013-91f28c640002",
                  "container.id": "cri-containerd-work00000000000000000000000000000000000000000002"}
    res_pop = {**res_worker, "service.name": "pop-api", "service.namespace": "pop", "service.version": "0.4.2+g9e8d7c6",
               "service.instance.id": "pop-api-7b8c9d0e1-a2b3c", "k8s.namespace.name": "pop",
               "k8s.deployment.name": "pop-api", "k8s.pod.name": "pop-api-7b8c9d0e1-a2b3c",
               "k8s.pod.uid": "8f2b1c40-9e7d-4a12-b013-91f28c640003",
               "container.id": "cri-containerd-pop000000000000000000000000000000000000000000003"}
    res_journal = {"service.name": "systemd-journald", "service.namespace": "platform",
                   "deployment.environment.name": "prod", "host.name": "talos-mouse", "aether.workload.kind": "host"}
    res_kubelet = {"service.name": "kubelet", "service.namespace": "platform", "deployment.environment.name": "prod",
                   "k8s.cluster.name": "aether-k8s", "k8s.node.name": "talos-mouse", "aether.workload.kind": "host"}

    http_ok = {"http.request.method": "GET", "http.route": "/v1/albums/{id}", "http.response.status_code": 200}
    http_score = {"http.request.method": "POST", "http.route": "/internal/score", "http.response.status_code": 200}
    http_sync = {"http.request.method": "POST", "http.route": "/v1/sync", "http.response.status_code": 502}

    resource_spans = [
        {"resource": {"attributes": _kv(res_pub)}, "scopeSpans": [{"scope": {"name": "caddy.http.tracing", "version": "2.10.0"}, "spans": [
            span(t_pub, s_pub, "GET /v1/albums/{id}", 2, 0, 240, {**http_ok, "http.request.header.authorization": "[REDACTED]"}),
        ]}]},
        {"resource": {"attributes": _kv(res_home)}, "scopeSpans": [{"scope": {"name": "caddy.http.tracing", "version": "2.10.0"}, "spans": [
            span(t_pub, s_home, "GET /v1/albums/{id}", 2, 10, 225, http_ok, parent=s_pub),
        ]}]},
        {"resource": {"attributes": _kv(res_lute)}, "scopeSpans": [{"scope": {"name": "otel_kit::axum", "version": "0.1.0"}, "spans": [
            span(t_pub, s_lute_srv, "GET /v1/albums/{id}", 2, 20, 210, http_ok, parent=s_home),
            span(t_pub, s_lute_cli, "POST /internal/score", 3, 120, 195, http_score, parent=s_lute_srv),
            span(t_int, s_lute_err, "POST /v1/sync", 2, 510, 575, http_sync, parent=s_pop_cli, status=2, msg="upstream sync rejected",
                 events=[{"timeUnixNano": str(base + 560 * ms), "name": "exception",
                          "attributes": _kv({"exception.type": "SyncError", "exception.message": "upstream failed with token=[REDACTED]"})}]),
            span(t_wait, s_wait_srv, "GET /v1/catalog", 2, 1000, 1200,
                 {"http.request.method": "GET", "http.route": "/v1/catalog", "http.response.status_code": 200}),
            span(t_wait, s_db_wait, "SELECT albums", 3, 1080, 1180, {"db.system.name": "sqlite"}, parent=s_wait_srv),
        ]}]},
        {"resource": {"attributes": _kv(res_worker)}, "scopeSpans": [{"scope": {"name": "otel_kit::worker", "version": "0.1.0"}, "spans": [
            span(t_pub, s_worker, "POST /internal/score", 2, 130, 185, http_score, parent=s_lute_cli),
        ]}]},
        {"resource": {"attributes": _kv(res_pop)}, "scopeSpans": [{"scope": {"name": "otel_kit::reqwest", "version": "0.1.0"}, "spans": [
            span(t_int, s_pop_cli, "POST /v1/sync", 3, 500, 590, http_sync, status=2, msg="502 Bad Gateway"),
        ]}]},
    ]

    resource_logs = [
        {"resource": {"attributes": _kv(res_pub)}, "scopeLogs": [{"scope": {"name": "caddy.http.log.access"}, "logRecords": [
            log(238, "INFO", "handled public request", {**http_ok, "aether.log.kind": "request"}, t_pub, s_pub),
        ]}]},
        {"resource": {"attributes": _kv(res_lute)}, "scopeLogs": [{"scope": {"name": "otel_kit::tracing_log"}, "logRecords": [
            log(80, "INFO", "computed album recommendations", {"aether.log.kind": "request"}, t_pub, s_lute_srv),
            log(565, "ERROR", "sync failed with redacted credential [REDACTED]", {"aether.log.kind": "request"}, t_int, s_lute_err),
            log(1190, "INFO", "catalog served", {"aether.log.kind": "request"}, t_wait, s_wait_srv),
        ]}]},
        {"resource": {"attributes": _kv(res_journal)}, "scopeLogs": [{"scope": {"name": "filelog.journald"}, "logRecords": [
            log(300, "INFO", "periodic node health check", {"aether.log.kind": "journal"}),
        ]}]},
    ]

    scrape_ts = str(base + 600_000 * ms)  # 10 min after exemplar to verify exemplar-time lookup
    resource_metrics = [{
        "resource": {"attributes": _kv(res_lute)},
        "scopeMetrics": [{"scope": {"name": "spanmetricsconnector"}, "metrics": [{
            "name": "http.server.request.duration", "unit": "s",
            "histogram": {"dataPoints": [
                {"startTimeUnixNano": str(base), "timeUnixNano": scrape_ts, "count": "2", "sum": 0.255,
                 "bucketCounts": ["0", "2", "0"], "explicitBounds": [0.05, 0.5], "attributes": _kv(http_ok),
                 "exemplars": [{"timeUnixNano": str(base + 210 * ms), "asDouble": 0.19, "traceId": t_pub, "spanId": s_lute_srv}]},
                {"startTimeUnixNano": str(base), "timeUnixNano": scrape_ts, "count": "1", "sum": 0.065,
                 "bucketCounts": ["0", "1", "0"], "explicitBounds": [0.05, 0.5], "attributes": _kv(http_sync),
                 "exemplars": [{"timeUnixNano": str(base + 575 * ms), "asDouble": 0.065, "traceId": t_int, "spanId": s_lute_err}]},
            ]},
        }]}],
    }]

    dictionary = {
        "stringTable": [
            "", "samples", "count", "cpu", "nanoseconds",
            "lute_core::handler::compute", "vfs_read", "kubelet::cadvisor::housekeeping",
            "profile.correlation.kind",
        ],
        "functionTable": [{"nameStrindex": 0}, {"nameStrindex": 5}, {"nameStrindex": 6}, {"nameStrindex": 7}],
        "locationTable": [{"lines": [{"functionIndex": 1}]}, {"lines": [{"functionIndex": 2}]}, {"lines": [{"functionIndex": 3}]}],
        "stackTable": [{"locationIndices": [1, 0]}, {"locationIndices": [2]}],
        "linkTable": [{}, {"traceId": t_pub, "spanId": s_lute_srv}],
        "attributeTable": [
            {"keyStrindex": 8, "value": {"stringValue": "exact_span"}},
            {"keyStrindex": 8, "value": {"stringValue": "workload_time_approx"}},
        ],
    }

    resource_profiles = [
        {"resource": {"attributes": _kv(res_lute)}, "scopeProfiles": [{"scope": {"name": "otelcol-ebpf-profiler", "version": "0.167.0"}, "profiles": [{
            "sampleType": {"typeStrindex": 1, "unitStrindex": 2},
            "periodType": {"typeStrindex": 3, "unitStrindex": 4},
            "period": "52631578", "timeUnixNano": str(base), "durationUnixNano": str(15_000 * ms),
            "samples": [
                {"stackIndex": 0, "linkIndex": 1, "attributeIndices": [0], "values": [],
                 "timestampsUnixNano": [str(base + 45 * ms), str(base + 98 * ms), str(base + 151 * ms)]},
                {"stackIndex": 0, "linkIndex": 0, "attributeIndices": [1], "values": [],
                 "timestampsUnixNano": [str(base + 1010 * ms)]},
            ],
        }]}]},
        {"resource": {"attributes": _kv(res_kubelet)}, "scopeProfiles": [{"scope": {"name": "pprof", "version": "0.167.0"}, "profiles": [{
            "sampleType": {"typeStrindex": 3, "unitStrindex": 4},
            "timeUnixNano": str(base), "durationUnixNano": str(60_000 * ms),
            "samples": [{"stackIndex": 1, "values": ["120000000"]}],
        }]}]},
    ]

    return {
        "resourceSpans": resource_spans, "resourceLogs": resource_logs,
        "resourceMetrics": resource_metrics, "resourceProfiles": resource_profiles,
        "dictionary": dictionary,
    }


def write_fixture(fixture: Dict[str, Any], destination: Path) -> List[Path]:
    if destination.suffix.lower() == ".json":
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(json.dumps(fixture, indent=2) + "\n", encoding="utf-8")
        return [destination]
    destination.mkdir(parents=True, exist_ok=True)
    splits = {
        "traces.json": {"resourceSpans": fixture["resourceSpans"]},
        "logs.json": {"resourceLogs": fixture["resourceLogs"]},
        "metrics.json": {"resourceMetrics": fixture["resourceMetrics"]},
        "profiles.json": {"resourceProfiles": fixture["resourceProfiles"], "dictionary": fixture["dictionary"]},
    }
    written = []
    for name, payload in splits.items():
        target = destination / name
        target.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        written.append(target)
    return written


def format_text_report(report: Dict[str, Any]) -> str:
    lines = [
        f"Aether OTLP Correlation Verification: {'PASS' if report['passed'] else 'FAIL'}",
        f"Signals present: {', '.join(k for k, v in report['signals_present'].items() if v) or 'none'}",
    ]
    if report["missing_signals"]:
        lines.append(f"Signals absent (gaps): {', '.join(report['missing_signals'])}")
    for name, check in report["checks"].items():
        lines.append(f"[{'PASS' if check['passed'] else 'FAIL'}] {name}: {json.dumps(check['metrics'], sort_keys=True)}")
        lines.extend(f"  WARN: {w}" for w in check["warnings"])
        lines.extend(f"  FAIL: {f}" for f in check["failures"])
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Read-only offline OTLP correlation verifier for Aether fixtures.")
    p.add_argument("--synthetic", action="store_true", help="Run against built-in deterministic synthetic fixture (default when no inputs given).")
    p.add_argument("--fixture", action="append", default=[], help="Offline OTLP JSON/NDJSON file or directory (repeatable).")
    p.add_argument("--traces", action="append", default=[], help="OTLP traces JSON/NDJSON file (repeatable).")
    p.add_argument("--logs", action="append", default=[], help="OTLP logs JSON/NDJSON file (repeatable).")
    p.add_argument("--metrics", action="append", default=[], help="OTLP metrics JSON/NDJSON file (repeatable).")
    p.add_argument("--profiles", action="append", default=[], help="OTLP profiles JSON/NDJSON file (repeatable).")
    p.add_argument("--write-fixture", help="Write deterministic synthetic fixture to a .json file or directory and exit.")
    p.add_argument("--redaction-marker", action="append", default=[], help="Extra redaction marker string (repeatable).")
    p.add_argument("--clock-skew-ms", type=int, default=DEFAULT_CLOCK_SKEW_MS, help=f"Allowed timestamp skew in ms (default: {DEFAULT_CLOCK_SKEW_MS}).")
    p.add_argument("--exemplar-window-sec", type=int, default=DEFAULT_EXEMPLAR_WINDOW_SEC, help=f"Exemplar lookup window in seconds (default: {DEFAULT_EXEMPLAR_WINDOW_SEC}).")
    p.add_argument("--allow-aged-out-exemplars", action="store_true", help="Warn instead of failing on aged-out exemplars.")
    p.add_argument("--require-all-signals", action="store_true", help="Fail unless traces, logs, metrics, and profiles are all present.")
    p.add_argument("--json", action="store_true", help="Emit JSON report.")
    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.write_fixture:
        written = write_fixture(build_synthetic_fixture(), Path(args.write_fixture))
        print("Wrote synthetic fixture:", ", ".join(str(p) for p in written))
        return 0

    raw_paths = [Path(p) for grp in (args.fixture, args.traces, args.logs, args.metrics, args.profiles) for p in grp]
    use_synthetic = args.synthetic or not raw_paths
    if use_synthetic and raw_paths:
        parser.error("cannot combine --synthetic with external fixture paths")
    try:
        if use_synthetic:
            docs, require_all = [build_synthetic_fixture()], True
        else:
            docs = [doc for path in expand_fixture_paths(raw_paths) for doc in load_json_or_ndjson(path)]
            require_all = args.require_all_signals
    except (OSError, ValueError) as exc:
        print(f"Error loading fixtures: {exc}", file=sys.stderr)
        return 2

    report = evaluate_bundle(
        load_bundle_from_docs(docs),
        markers=(*DEFAULT_REDACTION_MARKERS, *args.redaction_marker),
        clock_skew_ms=args.clock_skew_ms,
        exemplar_window_sec=args.exemplar_window_sec,
        allow_aged_out_exemplars=args.allow_aged_out_exemplars,
        require_all_signals=require_all,
    )
    print(json.dumps(report, indent=2, sort_keys=True) if args.json else format_text_report(report))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
