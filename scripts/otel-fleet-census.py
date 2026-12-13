#!/usr/bin/env python3
"""Reproducible fleet-wide four-signal observability census for Aether.

Snapshots Kubernetes pods (running + non-running/completed/prior incarnations
separately) and intersects them against ClickHouse telemetry over a fixed UTC
window:
  - Metrics  (otel.otel_metrics_gauge + otel.otel_metrics_sum by k8s.pod.uid)
  - Logs     (otel.otel_logs, separating valid IDs from actual TraceId+SpanId joins)
  - Traces   (otel.otel_traces, grouped by k8s.pod.uid, SpanKind, and producer)
  - Profiles (otel_private.otel_profiles via authorized aggregate query, or
              otel.profile_coverage_census_minute via --use-viewer-view)

Outputs machine-readable JSON (--json-out) and operator-readable Markdown
(--markdown-out) for repeatable before/after comparisons.
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from typing import Any

ZERO_TRACE_ID = "0" * 32
ZERO_SPAN_ID = "0" * 16

HEX_TRACE_RE = re.compile(r"^[0-9a-fA-F]{32}$")
HEX_SPAN_RE = re.compile(r"^[0-9a-fA-F]{16}$")

KATA_HYPERVISOR_PREFIXES = (
    "cloud-hypervisor",
    "containerd-shim-kata",
    "kata-runtime",
    "kata-agent",
    "qemu-system",
    "firecracker",
    "virtiofsd",
)

PROXY_SCOPE_TOKENS = (
    "istio",
    "envoy",
    "caddy",
    "cilium",
    "ingress",
    "gateway",
    "ztunnel",
    "traefik",
    "haproxy",
)

PROXY_SERVICE_TOKENS = (
    "istio",
    "envoy",
    "caddy",
    "cilium-envoy",
    "ztunnel",
    "traefik",
    "haproxy",
)

AUTO_SCOPE_TOKENS = (
    "ebpf",
    "beyla",
    "obi",
    "opentelemetry.instrumentation.",
    "@opentelemetry/instrumentation-",
    "io.opentelemetry.javaagent",
    "opentelemetry.auto",
    "auto-instrumentation",
    ".auto.",
)


def strip_runtime_prefix(cid: str) -> str:
    """Strip container runtime URI prefix (e.g. containerd://, cri-o://, docker://)."""
    if not cid:
        return ""
    cid = cid.strip()
    if "://" in cid:
        return cid.split("://", 1)[1]
    return cid


def parse_end_utc(end_utc: str | None) -> dt.datetime:
    """Parse --end-utc accepting 'YYYY-MM-DD HH:MM:SS' or ISO-8601 UTC."""
    if not end_utc:
        return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    raw = end_utc.strip()
    for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S%z"):
        try:
            parsed = dt.datetime.strptime(raw, fmt)
            if parsed.tzinfo is None:
                return parsed.replace(tzinfo=dt.timezone.utc)
            return parsed.astimezone(dt.timezone.utc).replace(microsecond=0)
        except ValueError:
            continue
    raise ValueError(
        f"Invalid --end-utc timestamp {end_utc!r}; expected 'YYYY-MM-DD HH:MM:SS' or 'YYYY-MM-DDTHH:MM:SSZ'"
    )


def normalize_span_kind(kind: str) -> str:
    """Normalize ClickHouse/OTLP SpanKind case-insensitively.

    Handles both Title-Case ClickHouse enum values ('Server', 'Client',
    'Internal', 'Consumer', 'Producer', 'Unspecified') and legacy OTLP strings
    ('SPAN_KIND_SERVER', etc.).
    """
    raw = (kind or "").strip().lower()
    if raw.startswith("span_kind_"):
        raw = raw[len("span_kind_") :]
    if raw in ("server", "client", "internal", "consumer", "producer", "unspecified"):
        return raw
    if not raw:
        return "unspecified"
    return raw


def is_error_status(status: str) -> bool:
    """Case-insensitive check for OTLP/ClickHouse error status ('Error' or 'STATUS_CODE_ERROR')."""
    raw = (status or "").strip().lower()
    return raw in ("error", "status_code_error")


def is_valid_trace_id(tid: str) -> bool:
    raw = (tid or "").strip()
    return bool(raw and raw != ZERO_TRACE_ID and HEX_TRACE_RE.match(raw))


def is_valid_span_id(sid: str) -> bool:
    raw = (sid or "").strip()
    return bool(raw and raw != ZERO_SPAN_ID and HEX_SPAN_RE.match(raw))


def is_kata_hypervisor_exe(exe: str) -> bool:
    raw = (exe or "").strip().lower()
    if not raw:
        return False
    return any(raw == p or raw.startswith(p) for p in KATA_HYPERVISOR_PREFIXES)


def resolve_owner(pod: dict[str, Any]) -> tuple[str, str]:
    """Resolve top-level Kubernetes workload owner (kind, name) for a pod."""
    meta = pod.get("metadata") or {}
    annotations = meta.get("annotations") or {}
    if "kubernetes.io/config.mirror" in annotations:
        return ("StaticPod", meta.get("name", ""))
    owners = meta.get("ownerReferences") or []
    if not owners:
        return ("Pod", meta.get("name", ""))
    ref = owners[0]
    kind = ref.get("kind", "Unknown")
    name = ref.get("name", "")
    if kind == "Node":
        return ("StaticPod", meta.get("name", ""))
    if kind == "ReplicaSet" and "-" in name:
        parts = name.rsplit("-", 1)
        if len(parts[1]) >= 5 and parts[1].isalnum():
            return ("Deployment", parts[0])
    if kind == "Job":
        parts = name.rsplit("-", 1)
        if len(parts) == 2 and parts[1].isdigit() and len(parts[1]) >= 7:
            return ("CronJob", parts[0])
    return (kind, name)


def classify_span_producer(scope_name: str, service_name: str = "") -> str:
    """Classify span producer into 'proxy', 'auto', 'app', or 'unknown'."""
    s = (scope_name or "").strip().lower()
    svc = (service_name or "").strip().lower()
    if any(tok in s for tok in PROXY_SCOPE_TOKENS) or any(
        tok in svc for tok in PROXY_SERVICE_TOKENS
    ):
        return "proxy"
    if any(tok in s for tok in AUTO_SCOPE_TOKENS) or s == "auto" or s.startswith("auto."):
        return "auto"
    if s:
        return "app"
    return "unknown"


def parse_k8s_snapshot(k8s_payload: dict[str, Any]) -> dict[str, Any]:
    """Partition Kubernetes pods into running pods and non-running/prior history."""
    running_pods: dict[str, dict[str, Any]] = {}
    history_pods: list[dict[str, Any]] = []
    cid_to_uid: dict[str, str] = {}
    prior_cid_to_meta: dict[str, dict[str, str]] = {}
    history_uids: set[str] = set()
    running_containers = 0

    for pod in k8s_payload.get("items") or []:
        meta = pod.get("metadata") or {}
        spec = pod.get("spec") or {}
        status = pod.get("status") or {}
        phase = status.get("phase") or ""
        uid = meta.get("uid") or ""
        ns = meta.get("namespace") or ""
        name = meta.get("name") or ""
        owner_kind, owner_name = resolve_owner(pod)
        annotations = meta.get("annotations") or {}
        mirror_val = annotations.get("kubernetes.io/config.mirror") or ""
        runtime_class = spec.get("runtimeClassName") or "default"
        node = spec.get("nodeName") or ""
        start_time = status.get("startTime") or ""

        c_records: list[dict[str, Any]] = []
        image_digests: list[str] = []

        for field in ("containerStatuses", "initContainerStatuses", "ephemeralContainerStatuses"):
            for cs in status.get(field) or []:
                state = cs.get("state") or {}
                last_state = cs.get("lastState") or {}
                is_running = "running" in state
                cid = strip_runtime_prefix(cs.get("containerID") or "")
                img_id = cs.get("imageID") or ""
                digest = img_id.split("@", 1)[1] if "@" in img_id else ""
                if digest:
                    image_digests.append(digest)

                prev_cid = strip_runtime_prefix(
                    (last_state.get("terminated") or {}).get("containerID") or ""
                )
                if prev_cid and prev_cid != cid:
                    prior_cid_to_meta[prev_cid] = {
                        "uid": uid,
                        "namespace": ns,
                        "pod": name,
                        "container": cs.get("name", ""),
                        "reason": "prior_incarnation",
                    }

                c_records.append(
                    {
                        "name": cs.get("name", ""),
                        "kind": field,
                        "running": is_running,
                        "container_id": cid,
                        "prior_container_id": prev_cid,
                        "image": cs.get("image", ""),
                        "image_digest": digest,
                    }
                )
                if phase == "Running" and is_running:
                    running_containers += 1
                    if cid:
                        cid_to_uid[cid] = uid
                elif cid:
                    prior_cid_to_meta[cid] = {
                        "uid": uid,
                        "namespace": ns,
                        "pod": name,
                        "container": cs.get("name", ""),
                        "reason": f"non_running_{phase.lower() or 'unknown'}",
                    }

        rec = {
            "uid": uid,
            "namespace": ns,
            "name": name,
            "owner_kind": owner_kind,
            "owner_name": owner_name,
            "node": node,
            "runtime_class": runtime_class,
            "image_digests": sorted(set(image_digests)),
            "start_time": start_time,
            "mirror": bool(mirror_val),
            "mirror_hash": mirror_val,
            "phase": phase,
            "containers": c_records,
            "labels": meta.get("labels") or {},
        }
        if phase == "Running" and uid:
            running_pods[uid] = rec
        else:
            history_pods.append(rec)
            if uid:
                history_uids.add(uid)

    kata_pod_uids = {
        uid for uid, p in running_pods.items() if "kata" in p["runtime_class"].lower()
    }
    vcluster_pod_uids = {
        uid for uid, p in running_pods.items() if p["namespace"].startswith("vc-")
    }
    static_pod_uids = {
        uid
        for uid, p in running_pods.items()
        if p["mirror"] or p["owner_kind"] == "StaticPod"
    }

    return {
        "running_pods": running_pods,
        "history_pods": history_pods,
        "history_uids": history_uids,
        "cid_to_uid": cid_to_uid,
        "prior_cid_to_meta": prior_cid_to_meta,
        "running_containers": running_containers,
        "kata_pod_uids": kata_pod_uids,
        "vcluster_pod_uids": vcluster_pod_uids,
        "static_pod_uids": static_pod_uids,
    }


def build_direct_profile_sql(start_str: str, start_15_str: str, end_str: str) -> str:
    return f"""
    SELECT
        ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        ResourceAttributes['container.id'] AS container_id,
        ResourceAttributes['k8s.node.name'] AS node_name,
        ResourceAttributes['process.executable.name'] AS process_exe,
        toUInt64(sum(length(TimestampsUnixNano))) AS samples_1h,
        toUInt64(sumIf(length(TimestampsUnixNano), Timestamp >= toDateTime64('{start_15_str}', 9, 'UTC'))) AS samples_15m,
        toUInt64(count()) AS rows_1h,
        toUInt64(countIf(TraceId NOT IN ('', '{ZERO_TRACE_ID}') AND SpanId NOT IN ('', '{ZERO_SPAN_ID}'))) AS linked_rows_1h
    FROM otel_private.otel_profiles
    WHERE Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
      AND Timestamp < toDateTime64('{end_str}', 9, 'UTC')
      AND SampleType = 'samples' AND SampleUnit = 'count'
      AND PeriodType = 'cpu' AND PeriodUnit = 'nanoseconds'
      AND Period > 0 AND empty(Values) AND notEmpty(TimestampsUnixNano)
    GROUP BY pod_uid, container_id, node_name, process_exe
    """


def build_viewer_profile_sql(
    columns: set[str], start_str: str, start_15_str: str, end_str: str
) -> str:
    """Build aggregate profile census SQL against otel.profile_coverage_census_minute.

    Adapts to column naming variants so Grafana Viewer queries never touch
    otel_private.otel_profiles directly.
    """
    bucket_col = "bucket" if "bucket" in columns else "minute"
    pod_uid_col = "pod_uid" if "pod_uid" in columns else "''"
    cid_col = "container_id" if "container_id" in columns else "''"
    node_col = (
        "node"
        if "node" in columns
        else ("node_name" if "node_name" in columns else "''")
    )
    exe_col = (
        "process_exe"
        if "process_exe" in columns
        else ("source_class" if "source_class" in columns else "''")
    )
    samples_col = (
        "samples"
        if "samples" in columns
        else ("sample_count" if "sample_count" in columns else "toUInt64(0)")
    )
    rows_col = (
        "profile_rows"
        if "profile_rows" in columns
        else ("rows" if "rows" in columns else "toUInt64(0)")
    )
    linked_col = (
        "linked_rows"
        if "linked_rows" in columns
        else ("trace_span_linked_rows" if "trace_span_linked_rows" in columns else "toUInt64(0)")
    )
    return f"""
    SELECT
        {pod_uid_col} AS pod_uid,
        {cid_col} AS container_id,
        {node_col} AS node_name,
        {exe_col} AS process_exe,
        toUInt64(sum({samples_col})) AS samples_1h,
        toUInt64(sumIf({samples_col}, {bucket_col} >= toDateTime('{start_15_str}', 'UTC'))) AS samples_15m,
        toUInt64(sum({rows_col})) AS rows_1h,
        toUInt64(sum({linked_col})) AS linked_rows_1h
    FROM otel.profile_coverage_census_minute
    WHERE {bucket_col} >= toDateTime('{start_str}', 'UTC')
      AND {bucket_col} < toDateTime('{end_str}', 'UTC')
    GROUP BY pod_uid, container_id, node_name, process_exe
    """


def build_logs_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        ResourceAttributes['k8s.namespace.name'] AS k8s_ns,
        ServiceName AS service_name,
        toUInt64(count()) AS log_rows,
        toUInt64(countIf(TraceId NOT IN ('', '{ZERO_TRACE_ID}'))) AS trace_id_rows,
        toUInt64(countIf(TraceId NOT IN ('', '{ZERO_TRACE_ID}') AND SpanId NOT IN ('', '{ZERO_SPAN_ID}'))) AS trace_span_rows
    FROM otel.otel_logs
    WHERE Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
      AND Timestamp < toDateTime64('{end_str}', 9, 'UTC')
    GROUP BY pod_uid, k8s_ns, service_name
    """


def build_traces_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        ResourceAttributes['k8s.namespace.name'] AS k8s_ns,
        ServiceName AS service_name,
        ScopeName AS scope_name,
        SpanKind AS span_kind,
        toUInt64(count()) AS span_count,
        toUInt64(uniqExact(TraceId)) AS unique_traces,
        toUInt64(countIf(ParentSpanId IN ('', '{ZERO_SPAN_ID}'))) AS root_spans,
        toUInt64(countIf(lower(StatusCode) IN ('error', 'status_code_error'))) AS error_spans
    FROM otel.otel_traces
    WHERE Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
      AND Timestamp < toDateTime64('{end_str}', 9, 'UTC')
    GROUP BY pod_uid, k8s_ns, service_name, scope_name, span_kind
    """


def build_log_trace_join_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        l.ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        toUInt64(count()) AS joined_log_rows,
        toUInt64(uniqExact(l.TraceId)) AS joined_traces
    FROM otel.otel_logs AS l
    INNER JOIN (
        SELECT DISTINCT TraceId, SpanId
        FROM otel.otel_traces
        WHERE Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
          AND Timestamp < toDateTime64('{end_str}', 9, 'UTC')
    ) AS t ON l.TraceId = t.TraceId AND l.SpanId = t.SpanId
    WHERE l.Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
      AND l.Timestamp < toDateTime64('{end_str}', 9, 'UTC')
      AND l.TraceId NOT IN ('', '{ZERO_TRACE_ID}')
      AND l.SpanId NOT IN ('', '{ZERO_SPAN_ID}')
    GROUP BY pod_uid
    """


def build_profile_trace_join_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        p.ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        p.ResourceAttributes['container.id'] AS container_id,
        toUInt64(count()) AS joined_profile_rows,
        toUInt64(uniqExact(p.TraceId)) AS joined_traces
    FROM otel_private.otel_profiles AS p
    INNER JOIN (
        SELECT DISTINCT TraceId, SpanId
        FROM otel.otel_traces
        WHERE Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
          AND Timestamp < toDateTime64('{end_str}', 9, 'UTC')
    ) AS t ON p.TraceId = t.TraceId AND p.SpanId = t.SpanId
    WHERE p.Timestamp >= toDateTime64('{start_str}', 9, 'UTC')
      AND p.Timestamp < toDateTime64('{end_str}', 9, 'UTC')
      AND p.TraceId NOT IN ('', '{ZERO_TRACE_ID}')
      AND p.SpanId NOT IN ('', '{ZERO_SPAN_ID}')
    GROUP BY pod_uid, container_id
    """


def build_metrics_uid_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        ResourceAttributes['k8s.pod.uid'] AS pod_uid,
        toUInt64(count()) AS metric_rows,
        toUInt64(uniqExact(MetricName)) AS unique_metrics
    FROM (
        SELECT ResourceAttributes, MetricName FROM otel.otel_metrics_gauge
        WHERE TimeUnix >= toDateTime64('{start_str}', 9, 'UTC')
          AND TimeUnix < toDateTime64('{end_str}', 9, 'UTC')
          AND ResourceAttributes['k8s.pod.uid'] != ''
        UNION ALL
        SELECT ResourceAttributes, MetricName FROM otel.otel_metrics_sum
        WHERE TimeUnix >= toDateTime64('{start_str}', 9, 'UTC')
          AND TimeUnix < toDateTime64('{end_str}', 9, 'UTC')
          AND ResourceAttributes['k8s.pod.uid'] != ''
    )
    GROUP BY pod_uid
    """


def build_metrics_app_sql(start_str: str, end_str: str) -> str:
    return f"""
    SELECT
        ServiceName AS service_name,
        ResourceAttributes['k8s.namespace.name'] AS k8s_ns,
        ResourceAttributes['service.namespace'] AS svc_ns,
        toUInt64(uniqExact(MetricName)) AS unique_metrics,
        toUInt64(count()) AS rows
    FROM otel.otel_metrics_sum
    WHERE TimeUnix >= toDateTime64('{start_str}', 9, 'UTC')
      AND TimeUnix < toDateTime64('{end_str}', 9, 'UTC')
      AND MetricName NOT LIKE 'k8s.%'
      AND MetricName NOT LIKE 'container_%'
      AND MetricName NOT LIKE 'system.%'
      AND MetricName NOT LIKE 'node_%'
      AND MetricName NOT LIKE 'kube_%'
    GROUP BY service_name, k8s_ns, svc_ns
    ORDER BY rows DESC
    LIMIT 200
    """


def compute_census(
    snapshot: dict[str, Any],
    prof_rows: list[dict[str, Any]],
    log_rows: list[dict[str, Any]],
    trace_rows: list[dict[str, Any]],
    log_trace_joins: list[dict[str, Any]],
    prof_trace_joins: list[dict[str, Any]],
    metric_uid_rows: list[dict[str, Any]],
    metric_app_rows: list[dict[str, Any]],
    window_meta: dict[str, Any],
    query_mode: str = "direct_clickhouse",
) -> dict[str, Any]:
    """Compute fleet census metrics and explicit denominators from raw inputs."""
    running_pods: dict[str, dict[str, Any]] = snapshot["running_pods"]
    history_pods: list[dict[str, Any]] = snapshot["history_pods"]
    history_uids: set[str] = snapshot["history_uids"]
    cid_to_uid: dict[str, str] = snapshot["cid_to_uid"]
    prior_cid_to_meta: dict[str, dict[str, str]] = snapshot["prior_cid_to_meta"]
    kata_pod_uids: set[str] = snapshot["kata_pod_uids"]
    vcluster_pod_uids: set[str] = snapshot["vcluster_pod_uids"]
    static_pod_uids: set[str] = snapshot["static_pod_uids"]

    # 1. Profiles
    pods_prof_1h: set[str] = set()
    pods_prof_1h_attributed: set[str] = set()
    pods_prof_15m: set[str] = set()
    cids_prof_1h: set[str] = set()
    pods_prof_valid_ids: set[str] = set()
    total_ebpf_samples = 0
    total_ebpf_samples_15m = 0
    total_linked_prof_rows = 0
    prof_by_node: Counter[str] = Counter()
    prof_container_samples = 0
    prof_kata_hypervisor_samples = 0
    prof_host_samples = 0
    prof_unmatched_cid_samples = 0
    prof_prior_or_history_cid_samples = 0
    kata_hypervisor_cids: set[str] = set()

    for r in prof_rows:
        s1h = int(r.get("samples_1h") or 0)
        s15 = int(r.get("samples_15m") or 0)
        lrows = int(r.get("linked_rows_1h") or 0)
        total_ebpf_samples += s1h
        total_ebpf_samples_15m += s15
        total_linked_prof_rows += lrows
        prof_by_node[r.get("node_name") or "unknown"] += s1h

        raw_uid = (r.get("pod_uid") or "").strip()
        cid = strip_runtime_prefix(r.get("container_id") or "")
        exe = (r.get("process_exe") or "").strip()

        resolved_uid = raw_uid
        if cid in cid_to_uid:
            cids_prof_1h.add(cid)
            if not resolved_uid:
                resolved_uid = cid_to_uid[cid]

        is_kata = (resolved_uid in kata_pod_uids) or is_kata_hypervisor_exe(exe)
        if is_kata:
            prof_kata_hypervisor_samples += s1h
            if cid:
                kata_hypervisor_cids.add(cid)
            if resolved_uid in running_pods:
                if s1h > 0:
                    pods_prof_1h.add(resolved_uid)
                if s15 > 0:
                    pods_prof_15m.add(resolved_uid)
                if raw_uid in running_pods and s1h > 0:
                    pods_prof_1h_attributed.add(raw_uid)
                if lrows > 0:
                    pods_prof_valid_ids.add(resolved_uid)
        elif resolved_uid in running_pods:
            prof_container_samples += s1h
            if s1h > 0:
                pods_prof_1h.add(resolved_uid)
            if s15 > 0:
                pods_prof_15m.add(resolved_uid)
            if raw_uid in running_pods and s1h > 0:
                pods_prof_1h_attributed.add(raw_uid)
            if lrows > 0:
                pods_prof_valid_ids.add(resolved_uid)
        elif cid:
            prof_unmatched_cid_samples += s1h
            if cid in prior_cid_to_meta or raw_uid in history_uids:
                prof_prior_or_history_cid_samples += s1h
        else:
            prof_host_samples += s1h

    pods_prof_trace_joined: set[str] = set()
    joined_profile_rows_total = 0
    for r in prof_trace_joins:
        uid = (r.get("pod_uid") or "").strip()
        cid = strip_runtime_prefix(r.get("container_id") or "")
        if not uid and cid in cid_to_uid:
            uid = cid_to_uid[cid]
        jrows = int(r.get("joined_profile_rows") or 0)
        joined_profile_rows_total += jrows
        if uid in running_pods and jrows > 0:
            pods_prof_trace_joined.add(uid)

    # 2. Logs
    pods_logs: set[str] = set()
    pods_logs_with_trace_id: set[str] = set()
    pods_logs_with_span_id: set[str] = set()
    log_rows_total = 0
    log_rows_valid_trace_id = 0
    log_rows_valid_trace_and_span_id = 0
    log_unattributed_rows = 0
    log_history_pod_rows = 0

    for r in log_rows:
        uid = (r.get("pod_uid") or "").strip()
        rows = int(r.get("log_rows") or 0)
        tid_rows = int(r.get("trace_id_rows") or 0)
        ts_rows = int(r.get("trace_span_rows") or 0)
        log_rows_total += rows
        log_rows_valid_trace_id += tid_rows
        log_rows_valid_trace_and_span_id += ts_rows

        if uid in running_pods:
            pods_logs.add(uid)
            if tid_rows > 0:
                pods_logs_with_trace_id.add(uid)
            if ts_rows > 0:
                pods_logs_with_span_id.add(uid)
        elif uid in history_uids:
            log_history_pod_rows += rows
        elif not uid:
            log_unattributed_rows += rows

    pods_log_trace_joined: set[str] = set()
    joined_log_rows_total = 0
    joined_log_traces_total = 0
    for r in log_trace_joins:
        uid = (r.get("pod_uid") or "").strip()
        jrows = int(r.get("joined_log_rows") or 0)
        jtraces = int(r.get("joined_traces") or 0)
        joined_log_rows_total += jrows
        joined_log_traces_total += jtraces
        if uid in running_pods and jrows > 0:
            pods_log_trace_joined.add(uid)

    # 3. Traces
    pods_spans: set[str] = set()
    pods_by_span_kind: dict[str, set[str]] = defaultdict(set)
    spans_by_kind: Counter[str] = Counter()
    spans_by_producer: Counter[str] = Counter()
    error_spans_total = 0
    root_spans_total = 0
    unattributed_spans = 0
    traced_services: dict[str, dict[str, Any]] = {}

    for r in trace_rows:
        uid = (r.get("pod_uid") or "").strip()
        cnt = int(r.get("span_count") or 0)
        kind = normalize_span_kind(r.get("span_kind") or "")
        prod = classify_span_producer(
            r.get("scope_name") or "", r.get("service_name") or ""
        )
        roots = int(r.get("root_spans") or 0)
        errs = int(r.get("error_spans") or 0)

        spans_by_kind[kind] += cnt
        spans_by_producer[prod] += cnt
        root_spans_total += roots
        error_spans_total += errs

        if uid in running_pods:
            pods_spans.add(uid)
            pods_by_span_kind[kind].add(uid)
        elif not uid:
            unattributed_spans += cnt

        key = f"{r.get('k8s_ns') or ''}/{r.get('service_name') or ''}/{r.get('scope_name') or ''}"
        entry = traced_services.setdefault(
            key,
            {
                "k8s_namespace": r.get("k8s_ns") or "",
                "service_name": r.get("service_name") or "",
                "scope_name": r.get("scope_name") or "",
                "producer": prod,
                "spans": 0,
                "server_spans": 0,
                "client_spans": 0,
                "internal_spans": 0,
                "consumer_spans": 0,
                "producer_spans": 0,
                "root_spans": 0,
                "error_spans": 0,
                "pod_uids": set(),
            },
        )
        entry["spans"] += cnt
        kind_field = f"{kind}_spans"
        if kind_field in entry:
            entry[kind_field] += cnt
        entry["root_spans"] += roots
        entry["error_spans"] += errs
        if uid in running_pods:
            entry["pod_uids"].add(uid)

    # 4. Metrics
    pods_metrics: set[str] = set()
    for r in metric_uid_rows:
        uid = (r.get("pod_uid") or "").strip()
        if uid in running_pods:
            pods_metrics.add(uid)

    # Overlaps & breakdowns
    pods_by_node = Counter(p["node"] for p in running_pods.values())
    prof_pods_by_node = Counter(running_pods[u]["node"] for u in pods_prof_1h)
    prof15_pods_by_node = Counter(running_pods[u]["node"] for u in pods_prof_15m)

    non_kata_running_uids = set(running_pods) - kata_pod_uids
    three_sig = pods_prof_1h & pods_spans & pods_logs
    four_sig_overlap = three_sig & pods_metrics
    direct_four_sig_joined = (
        pods_metrics & pods_log_trace_joined & pods_prof_trace_joined
    )

    # Explicit denominators per signal:
    # eligible, exercised, observed, attributed, directly_linked, missing
    total_running = len(running_pods)
    prof_eligible = len(non_kata_running_uids)
    prof_observed_eligible = len(pods_prof_1h & non_kata_running_uids)
    prof_attributed_eligible = len(pods_prof_1h_attributed & non_kata_running_uids)

    signal_denominators = {
        "metrics": {
            "eligible": total_running,
            "exercised": total_running,
            "observed": len(pods_metrics),
            "attributed": len(pods_metrics),
            "directly_linked": 0,  # exemplars not yet linked across fleet
            "missing": total_running - len(pods_metrics),
        },
        "logs": {
            "eligible": total_running,
            "exercised": len(pods_logs),
            "observed": len(pods_logs),
            "attributed": len(pods_logs),
            "directly_linked": len(pods_log_trace_joined),
            "missing": total_running - len(pods_logs),
        },
        "traces": {
            "eligible": total_running,
            "exercised": len(pods_spans),
            "observed": len(pods_spans),
            "attributed": len(pods_spans),
            "directly_linked": len(pods_log_trace_joined | pods_prof_trace_joined),
            "missing": total_running - len(pods_spans),
        },
        "profiles": {
            "eligible": prof_eligible,
            "ineligible_kata_guests": len(kata_pod_uids),
            "exercised": prof_observed_eligible,
            "observed": prof_observed_eligible,
            "attributed": prof_attributed_eligible,
            "directly_linked": len(pods_prof_trace_joined & non_kata_running_uids),
            "missing": prof_eligible - prof_observed_eligible,
        },
        "four_signal": {
            "eligible": prof_eligible,
            "exercised": len((pods_spans | pods_logs) & non_kata_running_uids),
            "observed": len(four_sig_overlap & non_kata_running_uids),
            "attributed": len(
                (four_sig_overlap & pods_prof_1h_attributed) & non_kata_running_uids
            ),
            "directly_linked": len(direct_four_sig_joined & non_kata_running_uids),
            "missing": prof_eligible - len(four_sig_overlap & non_kata_running_uids),
        },
    }

    # Special environment breakdowns (Kata & vCluster)
    vcluster_breakdown = {
        "running_pods": len(vcluster_pod_uids),
        "metrics_observed": len(pods_metrics & vcluster_pod_uids),
        "logs_observed": len(pods_logs & vcluster_pod_uids),
        "spans_observed": len(pods_spans & vcluster_pod_uids),
        "profiles_1h_observed": len(pods_prof_1h & vcluster_pod_uids),
        "directly_linked_logs": len(pods_log_trace_joined & vcluster_pod_uids),
    }
    kata_breakdown = {
        "running_pods": len(kata_pod_uids),
        "metrics_observed": len(pods_metrics & kata_pod_uids),
        "logs_observed": len(pods_logs & kata_pod_uids),
        "spans_observed": len(pods_spans & kata_pod_uids),
        "host_hypervisor_samples_1h": prof_kata_hypervisor_samples,
        "host_hypervisor_cids_1h": len(kata_hypervisor_cids),
        "guest_ebpf_profiles_1h": len(pods_prof_1h & kata_pod_uids),
        "note": "Kata guests run inside isolated microVM kernels; host eBPF sees cloud-hypervisor/shim CPU only, not guest-internal stacks.",
    }

    return {
        "window_utc": window_meta,
        "query_mode": query_mode,
        "denominators": {
            "running_pods": total_running,
            "running_containers": snapshot["running_containers"],
            "history_non_running_pods": len(history_pods),
            "prior_incarnation_containers": len(prior_cid_to_meta),
            "kata_running_pods": len(kata_pod_uids),
            "vcluster_running_pods": len(vcluster_pod_uids),
            "static_mirror_pods": len(static_pod_uids),
            "profile_eligible_non_kata_pods": prof_eligible,
        },
        "signal_denominators": signal_denominators,
        "coverage_by_pod_uid": {
            "metrics_1h": len(pods_metrics),
            "logs_1h": len(pods_logs),
            "spans_1h": len(pods_spans),
            "server_spans_1h": len(pods_by_span_kind["server"]),
            "client_spans_1h": len(pods_by_span_kind["client"]),
            "internal_spans_1h": len(pods_by_span_kind["internal"]),
            "consumer_spans_1h": len(pods_by_span_kind["consumer"]),
            "producer_spans_1h": len(pods_by_span_kind["producer"]),
            "profiles_15m": len(pods_prof_15m),
            "profiles_1h": len(pods_prof_1h),
            "profiles_1h_uid_attributed": len(pods_prof_1h_attributed),
            "container_ids_profiles_1h": len(cids_prof_1h),
            "three_signal_overlap_prof_span_log": len(three_sig),
            "four_signal_overlap_all": len(four_sig_overlap),
        },
        "correlation_and_joins": {
            "log_rows_total": log_rows_total,
            "log_rows_with_valid_trace_id": log_rows_valid_trace_id,
            "log_rows_with_valid_trace_and_span_id": log_rows_valid_trace_and_span_id,
            "pods_with_log_trace_id": len(pods_logs_with_trace_id),
            "pods_with_log_trace_and_span_id": len(pods_logs_with_span_id),
            "pods_with_actual_log_span_join": len(pods_log_trace_joined),
            "actual_joined_log_rows": joined_log_rows_total,
            "actual_joined_log_traces": joined_log_traces_total,
            "profile_rows_with_valid_trace_and_span_id": total_linked_prof_rows,
            "pods_with_profile_valid_ids": len(pods_prof_valid_ids),
            "pods_with_actual_profile_span_join": len(pods_prof_trace_joined),
            "actual_joined_profile_rows": joined_profile_rows_total,
            "direct_four_signal_joined_pods": len(direct_four_sig_joined),
        },
        "profiles_breakdown": {
            "samples_15m": total_ebpf_samples_15m,
            "samples_1h": total_ebpf_samples,
            "linked_rows": total_linked_prof_rows,
            "container_attributed_samples_1h": prof_container_samples,
            "host_samples_1h": prof_host_samples,
            "kata_hypervisor_samples_1h": prof_kata_hypervisor_samples,
            "unmatched_container_samples_1h": prof_unmatched_cid_samples,
            "unmatched_prior_or_completed_samples_1h": prof_prior_or_history_cid_samples,
            "samples_by_node": dict(sorted(prof_by_node.items())),
            "running_pods_vs_profiled_by_node": {
                n: {
                    "running_pods": pods_by_node[n],
                    "profiled_1h": prof_pods_by_node[n],
                    "profiled_15m": prof15_pods_by_node[n],
                }
                for n in sorted(pods_by_node)
            },
        },
        "traces_breakdown": {
            "spans_total": sum(spans_by_kind.values()),
            "root_spans_total": root_spans_total,
            "error_spans_total": error_spans_total,
            "unattributed_spans_total": unattributed_spans,
            "spans_by_kind": dict(sorted(spans_by_kind.items())),
            "spans_by_producer": dict(sorted(spans_by_producer.items())),
            "traced_services": [
                {**v, "pod_uids": len(v["pod_uids"])}
                for v in sorted(
                    traced_services.values(), key=lambda x: x["spans"], reverse=True
                )
            ],
        },
        "environment_breakdowns": {
            "kata": kata_breakdown,
            "vcluster": vcluster_breakdown,
        },
        "app_custom_metrics_top_services": metric_app_rows[:30],
        "unattributed_log_rows": log_unattributed_rows,
        "history_pod_log_rows": log_history_pod_rows,
    }


def render_markdown(summary: dict[str, Any]) -> str:
    """Render a repeatable Markdown census report for before/after comparisons."""
    win = summary["window_utc"]
    den = summary["denominators"]
    sig = summary["signal_denominators"]
    cov = summary["coverage_by_pod_uid"]
    cor = summary["correlation_and_joins"]
    prof = summary["profiles_breakdown"]
    tr = summary["traces_breakdown"]
    env = summary["environment_breakdowns"]

    lines: list[str] = [
        "# Aether Four-Signal Observability Census",
        "",
        f"- **Window (UTC):** `{win['start']}` to `{win['end']}` ({win['minutes']} minutes)",
        f"- **Query mode:** `{summary['query_mode']}`",
        "",
        "## Fleet Denominators",
        "",
        "| Metric | Count |",
        "| --- | ---: |",
        f"| Running pods | {den['running_pods']} |",
        f"| Running containers (incl. init/ephemeral) | {den['running_containers']} |",
        f"| Non-running / completed / prior pods (separate history) | {den['history_non_running_pods']} |",
        f"| Prior / terminated container incarnations | {den['prior_incarnation_containers']} |",
        f"| Profile-eligible non-Kata running pods | {den['profile_eligible_non_kata_pods']} |",
        f"| Kata microVM running pods | {den['kata_running_pods']} |",
        f"| vCluster running pods (`vc-*`) | {den['vcluster_running_pods']} |",
        f"| Static / mirror pods | {den['static_mirror_pods']} |",
        "",
        "## Explicit Per-Signal Denominators",
        "",
        "| Signal | Eligible | Exercised | Observed | Attributed (`k8s.pod.uid`) | Directly Linked (`TraceId+SpanId`) | Missing |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for name in ("metrics", "logs", "traces", "profiles", "four_signal"):
        row = sig[name]
        lines.append(
            f"| `{name}` | {row['eligible']} | {row['exercised']} | {row['observed']} | "
            f"{row['attributed']} | {row['directly_linked']} | {row['missing']} |"
        )

    lines.extend(
        [
            "",
            "## Correlation & Join Verification (Valid IDs vs Actual Joins)",
            "",
            "| Check | Count |",
            "| --- | ---: |",
            f"| Pods with logs carrying a valid `TraceId` | {cor['pods_with_log_trace_id']} |",
            f"| Pods with logs carrying valid `TraceId` + `SpanId` | {cor['pods_with_log_trace_and_span_id']} |",
            f"| Pods with **actual** `otel_logs` ↔ `otel_traces` join (`TraceId+SpanId`) | {cor['pods_with_actual_log_span_join']} |",
            f"| Actual joined log rows / unique traces | {cor['actual_joined_log_rows']} / {cor['actual_joined_log_traces']} |",
            f"| Profile rows carrying valid non-zero `TraceId` + `SpanId` | {cor['profile_rows_with_valid_trace_and_span_id']} |",
            f"| Pods with **actual** `otel_profiles` ↔ `otel_traces` join | {cor['pods_with_actual_profile_span_join']} |",
            f"| Three-signal overlap (profiles + spans + logs by UID, unjoined) | {cov['three_signal_overlap_prof_span_log']} |",
            f"| Four-signal overlap (all 4 by UID, unjoined) | {cov['four_signal_overlap_all']} |",
            f"| **Direct four-signal joined pods** (metrics + joined logs + joined profiles) | **{cor['direct_four_signal_joined_pods']}** |",
            "",
            "## Profiles Breakdown (eBPF CPU)",
            "",
            "| Category | Samples |",
            "| --- | ---: |",
            f"| Total eBPF samples (1h / 15m) | {prof['samples_1h']:,} / {prof['samples_15m']:,} |",
            f"| Container-attributed (running non-Kata pods) | {prof['container_attributed_samples_1h']:,} |",
            f"| Host kernel / node daemons | {prof['host_samples_1h']:,} |",
            f"| Kata hypervisor (`cloud-hypervisor` / `containerd-shim-kata*`) | {prof['kata_hypervisor_samples_1h']:,} |",
            f"| Unmatched container IDs (of which prior/completed) | {prof['unmatched_container_samples_1h']:,} ({prof['unmatched_prior_or_completed_samples_1h']:,}) |",
            "",
            "### Profile Coverage by Node",
            "",
            "| Node | Running Pods | Profiled (1h) | Profiled (15m) | Samples (1h) |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
    )
    for node, ndata in prof["running_pods_vs_profiled_by_node"].items():
        s = prof["samples_by_node"].get(node, 0)
        lines.append(
            f"| `{node}` | {ndata['running_pods']} | {ndata['profiled_1h']} | {ndata['profiled_15m']} | {s:,} |"
        )

    lines.extend(
        [
            "",
            "## Traces Breakdown (Kind & Producer)",
            "",
            f"- Total spans: **{tr['spans_total']:,}** (roots: {tr['root_spans_total']:,}, errors: {tr['error_spans_total']:,}, unattributed to pod UID: {tr['unattributed_spans_total']:,})",
            f"- By kind: `{json.dumps(tr['spans_by_kind'], sort_keys=True)}`",
            f"- By producer: `{json.dumps(tr['spans_by_producer'], sort_keys=True)}`",
            f"- Running pods with spans / server spans: **{cov['spans_1h']}** / **{cov['server_spans_1h']}**",
            "",
            "### Top Traced Services",
            "",
            "| Namespace | Service | Scope | Producer | Spans | Server | Errors | Running Pods |",
            "| --- | --- | --- | --- | ---: | ---: | ---: | ---: |",
        ]
    )
    for svc in tr["traced_services"][:25]:
        lines.append(
            f"| `{svc['k8s_namespace'] or '-'}` | `{svc['service_name']}` | `{svc['scope_name'] or '-'}` | "
            f"`{svc['producer']}` | {svc['spans']:,} | {svc['server_spans']:,} | {svc['error_spans']:,} | {svc['pod_uids']} |"
        )

    kata = env["kata"]
    vc = env["vcluster"]
    lines.extend(
        [
            "",
            "## Special Execution Environments",
            "",
            f"- **Kata microVMs ({kata['running_pods']} running pods):** metrics={kata['metrics_observed']}, logs={kata['logs_observed']}, spans={kata['spans_observed']}, host hypervisor samples={kata['host_hypervisor_samples_1h']:,} across {kata['host_hypervisor_cids_1h']} sandbox CIDs. {kata['note']}",
            f"- **vCluster `vc-*` ({vc['running_pods']} running pods):** metrics={vc['metrics_observed']}, logs={vc['logs_observed']}, spans={vc['spans_observed']}, profiles_1h={vc['profiles_1h_observed']}, directly_linked_logs={vc['directly_linked_logs']}.",
            "",
        ]
    )
    return "\n".join(lines)


def ch_query_direct(ch_url: str, user: str, password: str, sql: str) -> list[dict[str, Any]]:
    data = (sql.strip() + "\nFORMAT JSONEachRow\n").encode("utf-8")
    req = urllib.request.Request(ch_url, data=data, method="POST")
    auth = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
    req.add_header("Authorization", f"Basic {auth}")
    req.add_header("Content-Type", "text/plain; charset=utf-8")
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = resp.read().decode("utf-8")
    return [json.loads(line) for line in body.splitlines() if line.strip()]


def ch_query_grafana_viewer(
    grafana_url: str, token: str, sql: str, datasource_uid: str = "clickhouse"
) -> list[dict[str, Any]]:
    payload = {
        "queries": [
            {
                "datasource": {
                    "type": "grafana-clickhouse-datasource",
                    "uid": datasource_uid,
                },
                "format": 1,
                "rawSql": sql.strip(),
                "refId": "A",
                "queryType": "sql",
                "editorType": "sql",
            }
        ]
    }
    url = grafana_url.rstrip("/") + "/api/ds/query"
    req = urllib.request.Request(
        url, data=json.dumps(payload).encode("utf-8"), method="POST"
    )
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = json.loads(resp.read().decode("utf-8"))

    res = (body.get("results") or {}).get("A") or {}
    if res.get("error"):
        raise RuntimeError(f"Grafana ClickHouse query error: {res['error']}")
    frames = res.get("frames") or []
    if not frames:
        return []
    frame = frames[0]
    fields = [f.get("name") for f in (frame.get("schema") or {}).get("fields") or []]
    cols = (frame.get("data") or {}).get("values") or []
    if not fields or not cols:
        return []
    nrows = len(cols[0])
    return [{fields[c]: cols[c][i] for c in range(len(fields))} for i in range(nrows)]


def get_k8s_pods() -> dict[str, Any]:
    out = subprocess.check_output(["kubectl", "get", "pods", "-A", "-o", "json"], text=True)
    return json.loads(out)


def get_secret_from_sops(yq_expr: str) -> str:
    proc = subprocess.run(
        ["sops", "-d", "secrets/secrets.yml"],
        check=True,
        capture_output=True,
        text=True,
    )
    yq = subprocess.run(
        ["yq", "-r", yq_expr],
        input=proc.stdout,
        check=True,
        capture_output=True,
        text=True,
    )
    val = yq.stdout.strip()
    if not val or val == "null":
        raise RuntimeError(f"Secret path {yq_expr} missing in secrets/secrets.yml")
    return val


def get_ch_password() -> str:
    env_pw = os.environ.get("CLICKHOUSE_PASSWORD")
    if env_pw:
        return env_pw
    return get_secret_from_sops(".clickhouse.password")


def get_grafana_token() -> str:
    env_tok = os.environ.get("GRAFANA_SA_TOKEN")
    if env_tok:
        return env_tok
    return get_secret_from_sops(".grafana_sa_token")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Aether reproducible fleet-wide 4-signal observability census"
    )
    parser.add_argument(
        "--window-minutes",
        type=int,
        default=60,
        help="Lookback window in minutes (default: 60)",
    )
    parser.add_argument(
        "--end-utc",
        help="Fixed UTC end timestamp ('YYYY-MM-DD HH:MM:SS' or ISO-8601 Z; default: now)",
    )
    parser.add_argument(
        "--ch-url",
        default=os.environ.get("CLICKHOUSE_URL", "https://clickhouse.home.shdr.ch/"),
        help="ClickHouse HTTP URL (direct mode)",
    )
    parser.add_argument(
        "--ch-user",
        default=os.environ.get("CLICKHOUSE_USER", "aether"),
        help="ClickHouse user (direct mode)",
    )
    parser.add_argument(
        "--use-viewer-view",
        action="store_true",
        help="Query Grafana Viewer API + otel.profile_coverage_census_minute instead of otel_private.otel_profiles",
    )
    parser.add_argument(
        "--grafana-url",
        default=os.environ.get("GRAFANA_URL", "https://grafana.home.shdr.ch"),
        help="Grafana base URL (--use-viewer-view mode)",
    )
    parser.add_argument(
        "--json-out",
        help="Write full machine-readable JSON census report to this path",
    )
    parser.add_argument(
        "--markdown-out",
        help="Write operator-readable Markdown census report to this path",
    )
    parser.add_argument(
        "--quiet",
        action="store_true",
        help="Do not print full JSON to stdout (useful with --json-out/--markdown-out)",
    )
    args = parser.parse_args(argv)

    end_dt = parse_end_utc(args.end_utc)
    start_dt = end_dt - dt.timedelta(minutes=args.window_minutes)
    start_15_dt = end_dt - dt.timedelta(minutes=min(15, args.window_minutes))

    end_str = end_dt.strftime("%Y-%m-%d %H:%M:%S")
    start_str = start_dt.strftime("%Y-%m-%d %H:%M:%S")
    start_15_str = start_15_dt.strftime("%Y-%m-%d %H:%M:%S")

    snapshot = parse_k8s_snapshot(get_k8s_pods())

    if args.use_viewer_view:
        token = get_grafana_token()
        run_query = lambda sql: ch_query_grafana_viewer(args.grafana_url, token, sql)
        query_mode = "grafana_viewer_view"
        cols_rows = run_query(
            "SELECT name FROM system.columns WHERE database = 'otel' AND table = 'profile_coverage_census_minute'"
        )
        view_cols = {r["name"] for r in cols_rows if r.get("name")}
        if not view_cols:
            print(
                "ERROR: otel.profile_coverage_census_minute is not deployed yet; "
                "re-run without --use-viewer-view or deploy Track B aggregate view first.",
                file=sys.stderr,
            )
            return 2
        prof_sql = build_viewer_profile_sql(view_cols, start_str, start_15_str, end_str)
    else:
        ch_pass = get_ch_password()
        run_query = lambda sql: ch_query_direct(args.ch_url, args.ch_user, ch_pass, sql)
        query_mode = "direct_clickhouse"
        prof_sql = build_direct_profile_sql(start_str, start_15_str, end_str)

    prof_rows = run_query(prof_sql)
    log_rows = run_query(build_logs_sql(start_str, end_str))
    trace_rows = run_query(build_traces_sql(start_str, end_str))
    log_trace_joins = run_query(build_log_trace_join_sql(start_str, end_str))

    total_linked_prof = sum(int(r.get("linked_rows_1h") or 0) for r in prof_rows)
    if total_linked_prof > 0 and not args.use_viewer_view:
        prof_trace_joins = run_query(build_profile_trace_join_sql(start_str, end_str))
    else:
        prof_trace_joins = []

    metric_uid_rows = run_query(build_metrics_uid_sql(start_str, end_str))
    metric_app_rows = run_query(build_metrics_app_sql(start_str, end_str))

    summary = compute_census(
        snapshot=snapshot,
        prof_rows=prof_rows,
        log_rows=log_rows,
        trace_rows=trace_rows,
        log_trace_joins=log_trace_joins,
        prof_trace_joins=prof_trace_joins,
        metric_uid_rows=metric_uid_rows,
        metric_app_rows=metric_app_rows,
        window_meta={
            "start": start_str,
            "end": end_str,
            "minutes": args.window_minutes,
        },
        query_mode=query_mode,
    )

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(summary, f, indent=2, sort_keys=True)
            f.write("\n")

    if args.markdown_out:
        with open(args.markdown_out, "w", encoding="utf-8") as f:
            f.write(render_markdown(summary))

    if not args.quiet:
        print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
