#!/usr/bin/env python3
"""Generate Aether's versioned fleet observability inventory and ownership catalog.

Inspects:
  - Live Kubernetes controllers and pods (kubectl get deploy,sts,ds,cronjobs,pods -A -o json)
  - config/vm.yml
  - ansible/inventory/hosts.yml
  - tofu/k8s-platform/ (including namespace_contracts.tf)
  - tofu/k8s-apps/
  - nix/hosts/

Produces deterministic, sorted outputs:
  - config/observability-inventory.yaml
  - docs/observability-inventory.md
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import glob
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]

# Verified native OTel SDK workloads (from live OTLP exports + IaC + ClickHouse census).
# Used to build the explicit OBI / OTel Operator exclusion list so no app gets
# double-instrumented.
KNOWN_NATIVE_SDK_WORKLOADS: dict[tuple[str, str], dict[str, str]] = {
    ("acta", "acta"): {"language": "rust", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/acta.tf"},
    ("assay", "assay-api"): {"language": "nodejs", "sdk": "opentelemetry-js", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("assay", "assay-worker"): {"language": "nodejs", "sdk": "opentelemetry-js", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/assay.tf"},
    ("cicada", "cicada"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces (scope: cicada)"},
    ("cloud-audit", "vigil"): {"language": "go/rust", "sdk": "opentelemetry", "evidence": "OTEL_RESOURCE_ATTRIBUTES + tofu/k8s-platform/cloud_audit.tf"},
    ("colony-dev", "colonyd"): {"language": "detected-via-env", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"},
    ("daimyo-memory-eval", "memory-eval"): {"language": "python/rust", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/daimyo_memory_eval.tf"},
    ("daimyo-memory-eval", "memory-eval-longmemeval"): {"language": "python/rust", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/daimyo_memory_eval.tf"},
    ("daimyo-system", "daimyo-molecule"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces (scope: daimyo-molecule, Kata guest)"},
    ("daimyo-system", "daimyo-server"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces (scope: daimyo-server)"},
    ("delphi", "delphi"): {"language": "go", "sdk": "opentelemetry-go (otelhttp)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/delphi.tf"},
    ("deskplane", "deskplane-mcp"): {"language": "python", "sdk": "opentelemetry-python + fastmcp", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("hyperdx", "hyperdx"): {"language": "nodejs", "sdk": "opentelemetry-js (hdx-oss-api)", "evidence": "Live spans in otel_traces + tofu/k8s-platform/hyperdx/values.yaml"},
    ("kestra", "kestra-standalone"): {"language": "java", "sdk": "opentelemetry-java (Micronaut)", "evidence": "Live spans in otel_traces (scope: io.micronaut.http.server)"},
    ("litellm", "litellm"): {"language": "python", "sdk": "opentelemetry-python (litellm)", "evidence": "Live spans in otel_traces (scope: litellm) + tofu/k8s-apps/litellm.tf"},
    ("litellm", "moira"): {"language": "rust", "sdk": "opentelemetry-rust (moira)", "evidence": "Live spans in otel_traces (scope: moira) + tofu/k8s-apps/litellm.tf"},
    ("litellm", "moira-poller"): {"language": "rust", "sdk": "opentelemetry-rust (moira)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT + tofu/k8s-apps/litellm.tf"},
    ("meridian", "meridian"): {"language": "rust/ts", "sdk": "opentelemetry-otlp", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("mnemo", "mnemo"): {"language": "elixir/erlang", "sdk": "opentelemetry_{phoenix,ecto,oban}", "evidence": "Live spans in otel_traces + tofu/k8s-apps/mnemo.tf"},
    ("nix-cache", "ncps"): {"language": "go", "sdk": "opentelemetry-go (otelchi/otelsql/otelhttp)", "evidence": "Live spans in otel_traces (scope: github.com/kalbasit/ncps/*)"},
    ("openwebui", "openwebui"): {"language": "python", "sdk": "opentelemetry-python (fastapi/sqlalchemy)", "evidence": "Live spans in otel_traces + tofu/k8s-apps/openwebui.tf"},
    ("orion", "orion"): {"language": "nodejs", "sdk": "opentelemetry-js (SvelteKit)", "evidence": "Live spans in otel_traces (scope: sveltekit + @opentelemetry/instrumentation-*)"},
    ("osprey", "osprey"): {"language": "go", "sdk": "opentelemetry-go (otelhttp)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/osprey.tf"},
    ("personal-tasks", "daimyo-task-sandbox"): {"language": "rust", "sdk": "opentelemetry-rust (daimyo-sidecar)", "evidence": "Live spans in otel_traces (scope: daimyo-sidecar, Kata guest)"},
    ("pop", "hostgroup-pop"): {"language": "rust", "sdk": "opentelemetry-rust (wash-runtime)", "evidence": "Live spans in otel_traces (scope: runtime) + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("pop", "pop-api"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces (scope: pop) + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("pop", "pop-origin"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces (scope: pop) + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("siren", "lute"): {"language": "rust", "sdk": "opentelemetry-rust (lute-core / coupe/core)", "evidence": "Live spans in otel_traces (scope: coupe/core -> lute-core)"},
    ("topaz", "topaz-collector"): {"language": "rust/go", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/topaz.tf"},
    ("turmeric", "turmeric-turmeric-api"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("turmeric", "turmeric-turmeric-ingest"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("turmeric", "turmeric-turmeric-worker"): {"language": "rust", "sdk": "opentelemetry-rust", "evidence": "Live spans in otel_traces + OTEL_EXPORTER_OTLP_ENDPOINT"},
    ("wasmcloud-system", "hostgroup-daimyo"): {"language": "rust", "sdk": "opentelemetry-rust (wash-runtime)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf"},
    ("wasmcloud-system", "hostgroup-default"): {"language": "rust", "sdk": "opentelemetry-rust (wash-runtime)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf"},
    ("wasmcloud-system", "hostgroup-ops"): {"language": "rust", "sdk": "opentelemetry-rust (wash-runtime)", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-platform/wasmcloud.tf"},
    ("x-bridge", "x-bridge"): {"language": "rust/ts", "sdk": "opentelemetry-otlp", "evidence": "OTEL_EXPORTER_OTLP_ENDPOINT in tofu/k8s-apps/x_bridge.tf"},
}

DB_APPLIANCE_IMAGE_TOKENS = (
    "cloudnative-pg/postgresql",
    "cloudnative-vectorchord",
    "orion/postgres",
    "pgvector/pgvector",
    "postgis/postgis",
    "/postgres",
    "redis",
    "mongodb",
    "/mongo",
    "mysql",
    "mariadb",
    "meilisearch",
    "nats",
    "moby/buildkit",
    "clamav/clamav",
    "rustfs/rustfs",
    "nut-upsd",
    "valkey",
)

DB_APPLIANCE_NAME_TOKENS = (
    "-pg",
    "-cnpg",
    "-postgres",
    "-redis",
    "-mongo",
    "meilisearch",
    "aether-nats",
    "buildkitd",
    "pop-clamd",
    "wp-db",
    "daimyo-dev-s3",
    "ups-management",
)

PLATFORM_NAMESPACES = {
    "aether-k8s-arch-labeler",
    "aether-k8s-node-remediator",
    "agent-sandbox-system",
    "ceph-csi-cephfs",
    "cert-manager",
    "cloud-audit",
    "cnpg-system",
    "descheduler",
    "events",
    "external-secrets",
    "gitlab-agent",
    "gitlab-runner",
    "globalping",
    "goldilocks",
    "gpu-system",
    "grafana",
    "headlamp",
    "hyperdx",
    "istio-system",
    "kestra",
    "kube-system",
    "kubescape",
    "kyverno",
    "nix-cache",
    "node-healthcheck-operator-system",
    "observability",
    "system",
    "temporal",
    "tetragon",
    "trivy-system",
    "ups-management",
    "wasmcloud-system",
}

FIRST_PARTY_IMAGE_PREFIX = "registry.gitlab.home.shdr.ch/so/"

CATEGORY_TESTS: dict[str, str] = {
    "first_party_app": (
        "Send a read-only request with W3C traceparent (plus an unparented request) to the service endpoint; "
        "verify 1 server span with correct service.namespace/service.name/k8s.pod.uid, matching TraceId+SpanId "
        "in otel_logs, kubeletstats+app metrics, and eBPF CPU samples under active load."
    ),
    "third_party_app": (
        "Exercise a normal HTTP/RPC request through home/public gateway or service port; verify kubeletstats metrics, "
        "stdout/stderr file logs in otel_logs, eBPF CPU profile attribution by k8s.pod.uid, and either gateway/auto/OBI "
        "boundary spans (or documented native SDK spans when present)."
    ),
    "database_or_appliance": (
        "Run a client query from a traced caller; verify exporter/CNPG metrics in otel_metrics_*, service logs in otel_logs, "
        "eBPF CPU samples on the database pod UID, and client DB span from the calling service (appliances do not emit server traces)."
    ),
    "platform_controller": (
        "Verify controller metrics (Prometheus scrape / kubeletstats), structured controller logs in otel_logs, and eBPF CPU "
        "attribution in otel.profile_cpu_by_workload; confirm control-plane/operator health without injecting sidecars into core loops."
    ),
    "daemonset_agent": (
        "Confirm DaemonSet pod scheduled on every eligible node (amd64 + arm64 where applicable), kubeletstats + self-telemetry "
        "metrics, node-local logs, and host/container eBPF CPU accounting without self-tracing feedback loops."
    ),
    "cronjob_batch": (
        "Trigger or observe a scheduled run; verify Job pod appears in census history_pods, emits completion metrics and logs "
        "(and OTLP batch root span when instrumented), and does not fail checks for missing inbound HTTP server spans."
    ),
    "kata_microvm_guest": (
        "Run a task inside the Kata microVM; verify guest metrics/logs and guest-local OTLP traces (e.g. daimyo-sidecar / "
        "daimyo-molecule) arrive with k8s.pod.uid, while confirming host eBPF classifies VM overhead under kata_hypervisor "
        "(never misattributed as guest-internal stacks)."
    ),
    "vcluster_tenant": (
        "Verify host-cluster kubeletstats, node file logs, and eBPF profiles attribute synced vc-* pods on the host cluster; "
        "verify tenant-internal traces route through the vCluster otel-gateway without cross-tenant identity collisions."
    ),
    "dynamic_or_ephemeral": (
        "Observe an active session or CI job pod; verify pod UID appears in kubeletstats/logs during its lifetime and rolls cleanly "
        "into census prior/history accounting on termination without IP-reuse misattribution."
    ),
}

HOST_CATEGORY_TESTS: dict[str, str] = {
    "proxmox_hypervisor": (
        "Verify host_monitoring_agent metrics + journal logs + PVE exporter metrics in ClickHouse; confirm hypervisor-level "
        "kernel profiling accounts for both host processes and child LXC cgroups with zero LXC-side double sampling."
    ),
    "proxmox_lxc_shared_kernel": (
        "Verify aether.otel-agent (or vm_monitoring_agent on backup-stack) ships metrics and service/journal logs; assert NO "
        "eBPF CPU profiler runs inside the LXC (CPU profiling owned exclusively by parent Proxmox hypervisor)."
    ),
    "nixos_kvm_vm": (
        "Verify guest aether.otel-agent ships hostmetrics, Prometheus scrapes, and journal/file logs to monitoring-stack; "
        "on gateways verify Caddy tracing module and header sanitization separately before enabling trace export."
    ),
    "fedora_kvm_vm": (
        "Verify Ansible vm_monitoring_agent ships hostmetrics, gitlab-stream metrics (:9095), and journal logs to ClickHouse."
    ),
    "vyos_router_vm": (
        "Verify configure_otel.yml + vyos_exporter metrics and router syslog/journal logs arrive in ClickHouse; no app traces expected."
    ),
    "cloud_vm": (
        "Verify site_metrics_exporters (node_exporter + wireguard_exporter) scrape over WireGuard and journal logs ship to "
        "monitoring-stack; on link verify public Caddy edge propagation and header stripping."
    ),
    "cloud_vm_airgapped": (
        "Verify zero inbound ports and zero OTel/ClickHouse connectivity; validate signed outside-in sweep bundles in OCI "
        "metatron-morpheus-out bucket via metatron_morpheus_sync."
    ),
    "talos_k8s_node": (
        "Verify Ready node status, otel-daemonset agent + otel-profiler + node-exporter + Talos KmsgLogConfig (:5140) "
        "all emit fresh rows in ClickHouse and pass `task ctl -- cpu --json`."
    ),
}


def kubectl_json(resource: str) -> list[dict[str, Any]]:
    out = subprocess.check_output(
        ["kubectl", "get", resource, "-A", "-o", "json"], text=True
    )
    return json.loads(out).get("items") or []


def normalize_image_repo(image: str) -> str:
    if not image:
        return ""
    base = image.split("@", 1)[0]
    # Strip tag only if ':' occurs after the last '/'
    last_slash = base.rfind("/")
    last_colon = base.rfind(":")
    if last_colon > last_slash:
        base = base[:last_colon]
    return base


def parse_namespace_contracts(repo_root: Path) -> dict[str, dict[str, Any]]:
    path = repo_root / "tofu/k8s-platform/namespace_contracts.tf"
    txt = path.read_text(encoding="utf-8")
    specs: dict[str, dict[str, Any]] = {}

    # Match each top-level namespace block in namespace_contract_specs
    pattern = re.compile(r'^    "([a-z0-9-]+)"\s*=\s*\{(.*?)\n    \}', re.M | re.S)
    for m in pattern.finditer(txt):
        ns = m.group(1)
        body = m.group(2)

        def grab_str(key: str) -> str:
            km = re.search(rf'\b{key}\s*=\s*"([^"]*)"', body)
            return km.group(1) if km else ""

        hostnames: list[str] = []
        hm = re.search(r'\bhostnames\s*=\s*\[(.*?)\]', body, re.S)
        if hm:
            hostnames = sorted(re.findall(r'"([^"]+)"', hm.group(1)))

        source_file = grab_str("source_file")
        resolved_source = resolve_tf_source_path(repo_root, source_file)

        specs[ns] = {
            "tier": grab_str("tier") or "unknown",
            "owner": grab_str("owner") or "unknown",
            "backup": grab_str("backup") or "none",
            "exposure": grab_str("exposure") or "none",
            "description": grab_str("description"),
            "source_file_declared": source_file,
            "source_file_resolved": resolved_source,
            "hostnames": hostnames,
        }
    return specs


def resolve_tf_source_path(repo_root: Path, declared: str) -> str:
    if not declared:
        return ""
    if (repo_root / declared).exists():
        return declared
    # Map legacy tofu/home/kubernetes/<name>.tf -> tofu/k8s-platform/ or tofu/k8s-apps/
    fname = Path(declared).name
    for candidate_dir in ("tofu/k8s-platform", "tofu/k8s-apps"):
        cand = f"{candidate_dir}/{fname}"
        if (repo_root / cand).exists():
            return cand
    return ""


def map_namespaces_to_tf(
    repo_root: Path,
) -> tuple[dict[str, list[str]], dict[str, list[str]], set[str]]:
    """Map k8s namespaces and workload stems to OpenTofu files, and find OTLP files."""
    ns_to_files: dict[str, set[str]] = defaultdict(set)
    stem_to_files: dict[str, set[str]] = defaultdict(set)
    otlp_files: set[str] = set()

    for stack_dir in ("tofu/k8s-platform", "tofu/k8s-apps"):
        for tf_path in sorted((repo_root / stack_dir).glob("*.tf")):
            rel = str(tf_path.relative_to(repo_root))
            if tf_path.name in (
                "namespace_contracts.tf",
                "namespace_adoption.tf",
                "namespaces.tf",
                "main.tf",
                "outputs.tf",
                "variables.tf",
                "providers.tf",
            ):
                continue
            txt = tf_path.read_text(encoding="utf-8", errors="ignore")
            if "OTEL_EXPORTER_OTLP" in txt or "otel-daemonset-opentelemetry-collector" in txt:
                otlp_files.add(rel)

            stem_ns = tf_path.stem.replace("_", "-")
            stem_to_files[stem_ns].add(rel)
            ns_to_files[stem_ns].add(rel)

            for ns in re.findall(r'namespace\s*=\s*"([a-z0-9-]+)"', txt):
                ns_to_files[ns].add(rel)
            for ns in re.findall(r'namespace_names\["([a-z0-9-]+)"\]', txt):
                ns_to_files[ns].add(rel)
            for ns_var in re.findall(r'local\.([a-z0-9_]+)_namespace\b', txt):
                ns_to_files[ns_var.replace("_", "-")].add(rel)

    return (
        {k: sorted(v) for k, v in ns_to_files.items()},
        {k: sorted(v) for k, v in stem_to_files.items()},
        otlp_files,
    )


def strip_vcluster_pod_name(pod_name: str, labels: dict[str, str] | None = None) -> str:
    """Derive a stable logical workload name from a vCluster synced pod name.

    Uses vcluster.loft.sh/namespace when present so truncated pod names still
    report the exact virtual namespace.
    """
    vns_label = (labels or {}).get("vcluster.loft.sh/namespace") or ""
    m = re.match(r"^(.*?)-x-([a-z0-9-]+)-x-([a-z0-9-]+)$", pod_name)
    if m:
        raw_pod, vns = m.group(1), vns_label or m.group(2)
    else:
        parts = pod_name.split("-x-", 1)
        raw_pod = parts[0]
        vns = vns_label or (parts[1].split("-", 1)[0] if len(parts) > 1 and parts[1] else "vcluster")

    # Strip trailing truncated hash when vCluster hashed a long pod name
    raw_pod = re.sub(r"--[a-f0-9]{10}$", "", raw_pod)
    # Strip Deployment RS hash + pod random suffix: <name>-<7-10 alnum>-<5 alnum>
    m_dep = re.match(r"^(.+?)-[a-f0-9]{7,10}-[a-z0-9]{5}$", raw_pod)
    if m_dep:
        return f"{vns}/{m_dep.group(1)}"
    # Strip StatefulSet / CNPG ordinal suffix: <name>-0 or <name>-1
    m_sts = re.match(r"^(.+?)-\d+$", raw_pod)
    if m_sts:
        return f"{vns}/{m_sts.group(1)}"
    return f"{vns}/{raw_pod}"


def detect_live_otel_env(pod_spec: dict[str, Any]) -> list[str]:
    found: set[str] = set()
    for c in (pod_spec.get("containers") or []) + (pod_spec.get("initContainers") or []):
        for env in c.get("env") or []:
            name = env.get("name") or ""
            if name.startswith(
                (
                    "OTEL_EXPORTER_OTLP",
                    "OTEL_SERVICE_NAME",
                    "OTEL_RESOURCE_ATTRIBUTES",
                    "OTEL_TRACES_EXPORTER",
                )
            ):
                found.add(name)
    return sorted(found)


def is_database_or_appliance(name: str, images: list[str]) -> bool:
    lname = name.lower()
    # Operators are platform controllers, not data-plane database appliances
    if "operator" in lname or lname == "cnpg-cloudnative-pg":
        return False
    if any(tok in lname for tok in DB_APPLIANCE_NAME_TOKENS):
        return True
    if not images:
        return False
    # Check primary container image (first non-sidecar / main image) so an app with
    # an embedded redis sidecar (e.g. aiometadata) stays classified as an app.
    primary_img = images[0].lower()
    return any(tok in primary_img for tok in DB_APPLIANCE_IMAGE_TOKENS)


def is_first_party(images: list[str]) -> bool:
    for img in images:
        if img.startswith(FIRST_PARTY_IMAGE_PREFIX) and "/image-mirror/" not in img:
            return True
    return False


def classify_workload(
    ns: str,
    kind: str,
    name: str,
    runtime_class: str,
    images: list[str],
    contract_tier: str,
) -> str:
    if "kata" in runtime_class.lower():
        return "kata_microvm_guest"
    if ns.startswith("vc-"):
        return "vcluster_tenant"
    if kind == "DaemonSet":
        return "daemonset_agent"
    if kind == "CronJob":
        return "cronjob_batch"
    if kind in ("DynamicPod", "DeskplaneSession", "GitLabRunnerJob"):
        return "dynamic_or_ephemeral"
    if kind == "StaticPod":
        return "platform_controller"
    if kind == "Cluster" or is_database_or_appliance(name, images):
        return "database_or_appliance"
    if ns in PLATFORM_NAMESPACES or contract_tier == "platform":
        # Still distinguish first-party apps deployed in platform namespaces? No, keep platform clear,
        # except let's mark first_party_app cleanly for app namespaces!
        return "platform_controller"
    if is_first_party(images):
        return "first_party_app"
    return "third_party_app"


def build_signal_expectations(
    category: str,
    ns: str,
    name: str,
    native_sdk: bool,
    native_sdk_info: dict[str, str] | None,
) -> tuple[dict[str, dict[str, str]], bool, str]:
    """Return (signals_dict, obi_operator_excluded, exclusion_reason)."""
    sdk_desc = (
        f"{native_sdk_info['sdk']} ({native_sdk_info['language']})"
        if native_sdk_info
        else "native OTel SDK"
    )

    # Defaults for standard Kubernetes pods
    metrics = {
        "status": "expected",
        "path": "kubeletstats + k8s_cluster via otel-daemonset/otel-cluster",
        "reason": "",
    }
    logs = {
        "status": "expected",
        "path": "container stdout/stderr via otel-daemonset filelog",
        "reason": "",
    }
    profiles = {
        "status": "expected",
        "path": "19 Hz host eBPF CPU via otel-profiler (otel.profile_cpu_by_workload)",
        "reason": "",
    }
    traces: dict[str, str]

    obi_excluded = False
    excl_reason = ""

    if native_sdk:
        obi_excluded = True
        excl_reason = f"Already instrumented with {sdk_desc}; do not inject OBI or OTel Operator."
        traces = {
            "status": "expected",
            "path": f"Native OTLP export ({sdk_desc}) -> otel-daemonset",
            "reason": "",
        }
    elif category == "kata_microvm_guest":
        obi_excluded = True
        excl_reason = "Runs inside isolated Kata microVM kernel; host OBI/eBPF cannot attach to guest processes."
        traces = {
            "status": "partial",
            "path": "Guest-local OTLP SDK where present (e.g. daimyo-molecule / daimyo-sidecar); none for arbitrary user shell tasks",
            "reason": "Isolated guest kernel blocks host eBPF auto-tracing; only guest-local SDK spans can be emitted.",
        }
        profiles = {
            "status": "unavailable",
            "path": "Host eBPF observes cloud-hypervisor/containerd-shim-kata-v2 only (classified as kata_hypervisor)",
            "reason": "Kata microVM isolates guest kernel and user stacks from host perf/eBPF; guest-internal CPU stacks require an in-guest profiler.",
        }
    elif category == "database_or_appliance":
        obi_excluded = True
        excl_reason = "Stateful database/appliance; monitor via exporter metrics, logs, eBPF CPU, and caller client spans."
        traces = {
            "status": "unavailable",
            "path": "Caller-side DB/queue client spans only",
            "reason": "Database/cache/broker appliance does not emit native server traces; request latency is captured on caller client spans.",
        }
    elif category == "cronjob_batch":
        obi_excluded = True
        excl_reason = "Short-lived batch CronJob; use explicit batch OTLP spans or logs/metrics rather than HTTP auto-injection."
        traces = {
            "status": "unavailable",
            "path": "Job logs + kube_job metrics (optional OTLP batch root span if owned)",
            "reason": "Batch/scheduled job has no incoming HTTP/gRPC server boundary; short-lived runs may finish before eBPF sampling ticks.",
        }
        profiles = {
            "status": "partial",
            "path": "19 Hz host eBPF CPU when execution overlaps sampling ticks",
            "reason": "Short-lived or low-CPU cron executions may record zero samples during an observation window.",
        }
    elif category == "daemonset_agent":
        obi_excluded = True
        excl_reason = "Node-level system/CNI/CSI/telemetry DaemonSet; excluded from OBI/Operator to prevent self-tracing loops and privilege overlap."
        traces = {
            "status": "unavailable",
            "path": "Self-telemetry metrics + container/journal logs",
            "reason": "Infrastructure/node DaemonSet does not serve user request paths (and tracing collectors/profilers risks feedback loops).",
        }
    elif category == "vcluster_tenant":
        obi_excluded = True
        excl_reason = "Tenant-owned vCluster workload (vc-seven30); host cluster must not mutate tenant pods; tenant owns internal otel-gateway."
        traces = {
            "status": "partial",
            "path": "Tenant-internal otel-gateway inside vc-seven30 (not host-injected)",
            "reason": "Isolated tenant Kubernetes control plane owns application tracing; host observes infra metrics, container logs, and eBPF CPU.",
        }
    elif category == "dynamic_or_ephemeral":
        obi_excluded = True
        excl_reason = "Ephemeral CI runner or interactive sandbox session pod; not a persistent request-serving deployment."
        traces = {
            "status": "unavailable",
            "path": "Parent controller spans (e.g. deskplane-controller / GitLab CI pipeline) + pod logs",
            "reason": "Ephemeral session/CI execution pod is lifecycle-tracked by its parent controller rather than serving direct traced RPCs.",
        }
    elif category == "platform_controller":
        obi_excluded = True
        excl_reason = "Kubernetes control-plane or cluster operator; excluded from auto-injection to preserve cluster stability."
        traces = {
            "status": "unavailable",
            "path": "Controller Prometheus/OTel metrics + structured logs + eBPF CPU",
            "reason": "Cluster control-plane / reconciliation operator has no user-facing request trace contract unless natively enabled.",
        }
    elif category == "first_party_app":
        traces = {
            "status": "gap",
            "path": "Target: native OTel SDK (Track E: rust-otel-kit / Go / Node / Python)",
            "reason": "First-party app lacks native OTel SDK export today; planned for Track E native SDK adoption (prefer native over OBI).",
        }
    else:  # third_party_app without native SDK
        traces = {
            "status": "gap",
            "path": "Target: Home/Public gateway edge span + Track D OBI / runtime operator where compatible",
            "reason": "Third-party app has no native OTLP export configured; candidate for Track C gateway boundary spans and Track D OBI/Operator.",
        }

    # Kata pods that ALSO have a native SDK (e.g. daimyo-molecule, personal-tasks sidecar)
    if category == "kata_microvm_guest" and native_sdk:
        profiles = {
            "status": "unavailable",
            "path": "Host eBPF observes cloud-hypervisor/containerd-shim-kata-v2 only (classified as kata_hypervisor)",
            "reason": "Kata microVM isolates guest kernel/stacks from host eBPF; guest-local SDK emits traces/logs, host sees hypervisor CPU only.",
        }

    # Special case: telemetry collectors themselves
    if ns == "observability" and "otel" in name:
        obi_excluded = True
        excl_reason = "Telemetry pipeline component itself; strictly excluded from tracing/OBI to avoid recursive self-ingestion."

    return (
        {
            "metrics": metrics,
            "logs": logs,
            "traces": traces,
            "profiles": profiles,
        },
        obi_excluded,
        excl_reason,
    )


def build_k8s_inventory(
    repo_root: Path,
    contracts: dict[str, dict[str, Any]],
    ns_to_tf: dict[str, list[str]],
    stem_to_tf: dict[str, list[str]],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], dict[str, Any]]:
    deployments = kubectl_json("deployments")
    statefulsets = kubectl_json("statefulsets")
    daemonsets = kubectl_json("daemonsets")
    cronjobs = kubectl_json("cronjobs")
    pods = kubectl_json("pods")

    # Group running pods by (ns, owner_kind, owner_name) and capture special/unowned pods
    pods_by_controller: dict[tuple[str, str, str], list[dict[str, Any]]] = defaultdict(list)
    cnpg_clusters: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    static_pods: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    kata_standalone: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    vcluster_synced: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    dynamic_pods: dict[tuple[str, str, str], list[dict[str, Any]]] = defaultdict(list)

    running_pod_count = 0
    kata_running_pod_count = 0
    vcluster_running_pod_count = 0
    all_live_namespaces: set[str] = set()

    for p in pods:
        meta = p.get("metadata") or {}
        spec = p.get("spec") or {}
        status = p.get("status") or {}
        ns = meta.get("namespace") or ""
        name = meta.get("name") or ""
        phase = status.get("phase") or ""
        all_live_namespaces.add(ns)
        if phase != "Running":
            continue
        running_pod_count += 1
        rc = spec.get("runtimeClassName") or "default"
        if "kata" in rc.lower():
            kata_running_pod_count += 1
        if ns.startswith("vc-"):
            vcluster_running_pod_count += 1

        owners = meta.get("ownerReferences") or []
        annotations = meta.get("annotations") or {}

        if "kubernetes.io/config.mirror" in annotations or (owners and owners[0].get("kind") == "Node"):
            # Group static pods by base component name (strip -talos-<node>)
            base = re.sub(r"-talos-[a-z0-9-]+$", "", name)
            static_pods[(ns, base)].append(p)
            continue

        if ns.startswith("vc-") and owners and owners[0].get("kind") == "Service":
            logical = strip_vcluster_pod_name(name, meta.get("labels") or {})
            vcluster_synced[(ns, logical)].append(p)
            continue

        if owners:
            okind = owners[0].get("kind") or ""
            oname = owners[0].get("name") or ""
            if okind == "ReplicaSet" and "-" in oname:
                parts = oname.rsplit("-", 1)
                if len(parts[1]) >= 5 and parts[1].isalnum():
                    pods_by_controller[(ns, "Deployment", parts[0])].append(p)
                    continue
            if okind == "StatefulSet":
                pods_by_controller[(ns, "StatefulSet", oname)].append(p)
                continue
            if okind == "DaemonSet":
                pods_by_controller[(ns, "DaemonSet", oname)].append(p)
                continue
            if okind == "Job":
                parts = oname.rsplit("-", 1)
                if len(parts) == 2 and parts[1].isdigit() and len(parts[1]) >= 7:
                    pods_by_controller[(ns, "CronJob", parts[0])].append(p)
                    continue
            if okind == "Cluster":
                cnpg_clusters[(ns, oname)].append(p)
                continue
            if okind == "Sandbox" and "kata" in rc.lower():
                kata_standalone[(ns, "dev-sandbox")].append(p)
                continue
            if okind == "DeskplaneSession":
                dynamic_pods[(ns, "DeskplaneSession", "deskplane-session")].append(p)
                continue
            dynamic_pods[(ns, okind, oname)].append(p)
        else:
            if "kata" in rc.lower():
                kata_standalone[(ns, "daimyo-task-sandbox")].append(p)
            elif ns == "gitlab-runner" and name.startswith("runner-"):
                dynamic_pods[(ns, "GitLabRunnerJob", "gitlab-runner-job")].append(p)
            else:
                dynamic_pods[(ns, "DynamicPod", name)].append(p)

    workloads: list[dict[str, Any]] = []
    unowned_or_discovered: list[dict[str, Any]] = []

    def add_workload(
        ns: str,
        kind: str,
        name: str,
        pod_spec: dict[str, Any],
        matching_pods: list[dict[str, Any]],
        desired_replicas: int | None = None,
        extra_note: str = "",
    ) -> None:
        contract = contracts.get(ns) or {}
        # Prefer exact workload-name .tf match when present (e.g. sonarr.tf, comfyui.tf)
        direct_stem = stem_to_tf.get(name, [])
        iac_files = sorted(
            set(direct_stem)
            | set(ns_to_tf.get(ns, []))
            | (
                {contract["source_file_resolved"]}
                if contract.get("source_file_resolved")
                else set()
            )
        )
        # Keep exact workload match first for clean display
        if direct_stem:
            iac_files = sorted(direct_stem) + [f for f in iac_files if f not in direct_stem]

        if ns.startswith("vc-") and kind == "VClusterSyncedWorkload":
            iac_stack = "vcluster-tenant"
            iac_files = ["tofu/k8s-platform/vcluster.tf"]
        elif contract.get("tier") == "app" and any(f.startswith("tofu/k8s-apps/") for f in iac_files):
            iac_stack = "k8s-apps"
        elif any(f.startswith("tofu/k8s-platform/") for f in iac_files):
            iac_stack = "k8s-platform"
        elif any(f.startswith("tofu/k8s-apps/") for f in iac_files):
            iac_stack = "k8s-apps"
        else:
            iac_stack = "unowned"

        # Preserve container order from pod_spec so images[0] is the primary container
        ordered_images: list[str] = []
        seen_imgs: set[str] = set()
        for c in pod_spec.get("containers") or []:
            repo_img = normalize_image_repo(c.get("image") or "")
            if repo_img and repo_img not in seen_imgs:
                ordered_images.append(repo_img)
                seen_imgs.add(repo_img)
        extra_imgs: set[str] = set()
        for mp in matching_pods:
            for c in (mp.get("spec") or {}).get("containers") or []:
                repo_img = normalize_image_repo(c.get("image") or "")
                if repo_img and repo_img not in seen_imgs:
                    extra_imgs.add(repo_img)
        images = ordered_images + sorted(extra_imgs)

        rc = pod_spec.get("runtimeClassName") or "default"
        if rc == "default" and matching_pods:
            rcs = sorted(
                {(mp.get("spec") or {}).get("runtimeClassName") or "default" for mp in matching_pods}
            )
            rc = rcs[0] if len(rcs) == 1 else ",".join(rcs)

        otel_envs = set(detect_live_otel_env(pod_spec))
        for mp in matching_pods:
            otel_envs.update(detect_live_otel_env(mp.get("spec") or {}))

        known_sdk = KNOWN_NATIVE_SDK_WORKLOADS.get((ns, name))
        native_sdk = bool(known_sdk) or any(
            e.startswith("OTEL_EXPORTER_OTLP") for e in otel_envs
        )

        category = classify_workload(
            ns=ns,
            kind=kind,
            name=name,
            runtime_class=rc,
            images=images,
            contract_tier=contract.get("tier") or "",
        )
        signals, obi_excluded, excl_reason = build_signal_expectations(
            category=category,
            ns=ns,
            name=name,
            native_sdk=native_sdk,
            native_sdk_info=known_sdk,
        )

        entry: dict[str, Any] = {
            "id": f"{ns}/{kind}/{name}",
            "k8s_namespace": ns,
            "kind": kind,
            "name": name,
            "service_namespace": ns,
            "service_name": name,
            "category": category,
            "owner": contract.get("owner") or "unowned",
            "tier": contract.get("tier") or "unknown",
            "exposure": contract.get("exposure") or "none",
            "hostnames": contract.get("hostnames") or [],
            "iac_stack": iac_stack,
            "iac_files": iac_files,
            "runtime_class": rc,
            "running_pods": len(matching_pods),
            "desired_replicas": desired_replicas,
            "images": images,
            "native_sdk": native_sdk,
            "native_sdk_details": known_sdk or (
                {"language": "detected-via-env", "sdk": "opentelemetry-otlp", "evidence": ", ".join(sorted(otel_envs))}
                if native_sdk
                else None
            ),
            "obi_operator_excluded": obi_excluded,
            "obi_operator_exclusion_reason": excl_reason,
            "signals": signals,
            "verification_test": CATEGORY_TESTS[category],
        }
        if extra_note:
            entry["notes"] = extra_note
        workloads.append(entry)

        # Flag unowned / legacy / guest / dynamic workloads for operator triage
        if iac_stack == "unowned":
            unowned_reason = "Namespace/workload has no Aether OpenTofu manifest (legacy or external workload)"
        elif kind in ("DynamicPod", "DeskplaneSession", "GitLabRunnerJob"):
            unowned_reason = f"Dynamic/ephemeral runtime workload ({kind}) outside static controller IaC"
        elif contract.get("tier") == "guest":
            unowned_reason = "Guest-tier workload; verify ownership and telemetry trust boundary"
        else:
            unowned_reason = ""

        if unowned_reason:
            unowned_or_discovered.append(
                {
                    "id": entry["id"],
                    "k8s_namespace": ns,
                    "kind": kind,
                    "name": name,
                    "owner": entry["owner"],
                    "tier": entry["tier"],
                    "iac_stack": iac_stack,
                    "running_pods": len(matching_pods),
                    "reason": unowned_reason,
                }
            )

    for d in deployments:
        ns = d["metadata"]["namespace"]
        name = d["metadata"]["name"]
        spec = d.get("spec") or {}
        tpl_spec = (spec.get("template") or {}).get("spec") or {}
        add_workload(
            ns,
            "Deployment",
            name,
            tpl_spec,
            pods_by_controller.get((ns, "Deployment", name), []),
            desired_replicas=spec.get("replicas", 1),
        )

    for s in statefulsets:
        ns = s["metadata"]["namespace"]
        name = s["metadata"]["name"]
        spec = s.get("spec") or {}
        tpl_spec = (spec.get("template") or {}).get("spec") or {}
        add_workload(
            ns,
            "StatefulSet",
            name,
            tpl_spec,
            pods_by_controller.get((ns, "StatefulSet", name), []),
            desired_replicas=spec.get("replicas", 1),
        )

    for ds in daemonsets:
        ns = ds["metadata"]["namespace"]
        name = ds["metadata"]["name"]
        spec = ds.get("spec") or {}
        tpl_spec = (spec.get("template") or {}).get("spec") or {}
        desired = (ds.get("status") or {}).get("desiredNumberScheduled", 0)
        add_workload(
            ns,
            "DaemonSet",
            name,
            tpl_spec,
            pods_by_controller.get((ns, "DaemonSet", name), []),
            desired_replicas=desired,
        )

    for cj in cronjobs:
        ns = cj["metadata"]["namespace"]
        name = cj["metadata"]["name"]
        spec = cj.get("spec") or {}
        tpl_spec = (
            ((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}
        ).get("spec") or {}
        schedule = spec.get("schedule") or ""
        add_workload(
            ns,
            "CronJob",
            name,
            tpl_spec,
            pods_by_controller.get((ns, "CronJob", name), []),
            desired_replicas=0,
            extra_note=f"Schedule: {schedule}" if schedule else "",
        )

    for (ns, cname), mpods in sorted(cnpg_clusters.items()):
        add_workload(
            ns,
            "Cluster",
            cname,
            mpods[0].get("spec") or {},
            mpods,
            desired_replicas=len(mpods),
            extra_note="CloudNativePG PostgreSQL cluster",
        )

    for (ns, base), mpods in sorted(static_pods.items()):
        add_workload(
            ns,
            "StaticPod",
            base,
            mpods[0].get("spec") or {},
            mpods,
            desired_replicas=len(mpods),
            extra_note="Talos control-plane static mirror pod",
        )

    for (ns, kname), mpods in sorted(kata_standalone.items()):
        add_workload(
            ns,
            "KataSandbox",
            kname,
            mpods[0].get("spec") or {},
            mpods,
            desired_replicas=len(mpods),
            extra_note="Dynamic Kata microVM sandbox/task pod (runtimeClass: kata-reclaim)",
        )

    for (ns, logical), mpods in sorted(vcluster_synced.items()):
        add_workload(
            ns,
            "VClusterSyncedWorkload",
            logical,
            mpods[0].get("spec") or {},
            mpods,
            desired_replicas=len(mpods),
            extra_note="Synced into host cluster from vCluster tenant control plane",
        )

    for (ns, dkind, dname), mpods in sorted(dynamic_pods.items()):
        add_workload(
            ns,
            dkind,
            dname,
            mpods[0].get("spec") or {},
            mpods,
            desired_replicas=len(mpods),
            extra_note="Ephemeral/dynamic runtime pod",
        )

    workloads.sort(key=lambda w: (w["category"], w["k8s_namespace"], w["kind"], w["name"]))
    unowned_or_discovered.sort(key=lambda u: (u["k8s_namespace"], u["kind"], u["name"]))

    stats = {
        "total_workloads": len(workloads),
        "live_namespaces": len(all_live_namespaces),
        "running_pods_total": running_pod_count,
        "kata_running_pods": kata_running_pod_count,
        "vcluster_running_pods": vcluster_running_pod_count,
        "deployments": len(deployments),
        "statefulsets": len(statefulsets),
        "daemonsets": len(daemonsets),
        "cronjobs": len(cronjobs),
        "cnpg_clusters": len(cnpg_clusters),
        "static_pod_groups": len(static_pods),
        "vcluster_synced_workloads": len(vcluster_synced),
        "by_category": dict(sorted(Counter(w["category"] for w in workloads).items())),
        "native_sdk_count": sum(1 for w in workloads if w["native_sdk"]),
        "obi_excluded_count": sum(1 for w in workloads if w["obi_operator_excluded"]),
        "unowned_or_dynamic_count": len(unowned_or_discovered),
    }
    return workloads, unowned_or_discovered, stats


def build_non_k8s_host_inventory(repo_root: Path) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    vm_cfg = yaml.safe_load((repo_root / "config/vm.yml").read_text(encoding="utf-8"))
    ans_inv = yaml.safe_load(
        (repo_root / "ansible/inventory/hosts.yml").read_text(encoding="utf-8")
    )

    home_children = ans_inv["all"]["children"]["home"]["children"]
    pve_hosts = sorted((home_children["machines"]["hosts"] or {}).keys())
    nixos_hosts_dir = {
        p.name for p in (repo_root / "nix/hosts").iterdir() if p.is_dir() and p.name != "common"
    }

    # Determine which NixOS hosts use proxmox-lxc.nix
    nixos_lxc_set: set[str] = set()
    for h in nixos_hosts_dir:
        dfile = repo_root / "nix/hosts" / h / "default.nix"
        if not dfile.exists():
            continue
        txt = dfile.read_text(encoding="utf-8")
        if (
            "proxmox-lxc" in txt
            or "technitium-resolver.nix" in txt
            or "adguard-resolver.nix" in txt
        ):
            nixos_lxc_set.add(h)

    hosts: list[dict[str, Any]] = []

    # 1. 5 Proxmox hypervisors
    for pve in pve_hosts:
        hosts.append(
            {
                "name": pve,
                "category": "proxmox_hypervisor",
                "os": "Proxmox VE (Debian)",
                "placement": "homelab-baremetal",
                "parent_hypervisor": None,
                "shared_kernel": False,
                "owner": "aether",
                "iac_files": ["ansible/inventory/hosts.yml", "ansible/playbooks/setup_host_monitoring_agents.yml"],
                "telemetry_agent": "host_monitoring_agent (OTel Collector) + PVE exporter on monitoring-stack",
                "cpu_profiling_policy": "Host-level kernel profiling owns CPU accounting for host processes AND all child shared-kernel LXCs.",
                "signals": {
                    "metrics": {"status": "expected", "path": "host_monitoring_agent + PVE exporter", "reason": ""},
                    "logs": {"status": "expected", "path": "systemd journal -> ClickHouse otel_logs", "reason": ""},
                    "traces": {"status": "unavailable", "path": "None", "reason": "Bare-metal virtualization hypervisor; no user request RPC boundary."},
                    "profiles": {"status": "planned_host_only", "path": "Hypervisor-level eBPF profiler (Track F); sole profiler for child LXCs", "reason": "Not yet deployed on Proxmox hosts; will cover hypervisor + child LXC cgroups without LXC-side duplication."},
                },
                "verification_test": HOST_CATEGORY_TESTS["proxmox_hypervisor"],
            }
        )

    # 2. Proxmox guests from config/vm.yml (excluding Talos nodes and ephemeral builders)
    lxc_vm_keys = {
        "adguard",
        "adguard_secondary",
        "backup_stack",
        "bastion",
        "estate_scanner",
        "keycloak",
        "nfs",
        "openbao",
        "seaweedfs",
        "step_ca",
    }
    ephemeral_keys = {"bazzite_builder", "vyos_packer"}

    for key, cfg in sorted(vm_cfg.items()):
        if key.startswith("talos_"):
            role = cfg.get("role", "worker")
            platform = cfg.get("platform", "proxmox-vm")
            arch = cfg.get("arch", "amd64")
            parent = cfg.get("node") if platform != "baremetal" else None
            hosts.append(
                {
                    "name": cfg["name"],
                    "category": "talos_k8s_node",
                    "os": f"Talos Linux ({arch})",
                    "placement": f"proxmox/{parent}" if parent else f"baremetal/{cfg.get('model', 'rpi')}",
                    "parent_hypervisor": parent,
                    "shared_kernel": False,
                    "owner": "aether",
                    "iac_files": ["config/vm.yml", "tofu/home/talos_cluster.tf", "tofu/k8s-platform/otel_collector.tf", "tofu/k8s-platform/otel_profiling.tf"],
                    "telemetry_agent": "otel-daemonset + otel-profiler (19 Hz eBPF) + node-exporter + Talos KmsgLogConfig (:5140)",
                    "cpu_profiling_policy": f"Dedicated otel-profiler DaemonSet (19 Hz eBPF) active on node ({role}).",
                    "signals": {
                        "metrics": {"status": "expected", "path": "otel-daemonset hostmetrics/kubeletstats + node-exporter", "reason": ""},
                        "logs": {"status": "expected", "path": "otel-daemonset filelog + Talos KmsgLogConfig -> monitoring-stack:5140", "reason": ""},
                        "traces": {"status": "unavailable", "path": "None (node OS)", "reason": "Immutable Kubernetes node OS; traces belong to pods/control-plane workloads."},
                        "profiles": {"status": "expected", "path": "otel-profiler 19 Hz eBPF -> otel_private.otel_profiles", "reason": ""},
                    },
                    "verification_test": HOST_CATEGORY_TESTS["talos_k8s_node"],
                }
            )
            continue

        if key in ephemeral_keys:
            hosts.append(
                {
                    "name": cfg["name"],
                    "category": "ephemeral_builder_vm",
                    "os": "Temporary image builder VM",
                    "placement": f"proxmox/{cfg.get('node', 'unknown')}",
                    "parent_hypervisor": cfg.get("node"),
                    "shared_kernel": False,
                    "owner": "aether",
                    "iac_files": ["config/vm.yml"],
                    "telemetry_agent": "None (ephemeral; destroyed immediately after image build)",
                    "cpu_profiling_policy": "Excluded (ephemeral build VM, not continuously running).",
                    "signals": {
                        "metrics": {"status": "unavailable", "path": "None", "reason": "Ephemeral Packer/image-builder VM destroyed after each build."},
                        "logs": {"status": "unavailable", "path": "Ansible/Packer stdout during build", "reason": "Ephemeral VM has no persistent runtime."},
                        "traces": {"status": "unavailable", "path": "None", "reason": "Ephemeral build VM."},
                        "profiles": {"status": "unavailable", "path": "None", "reason": "Ephemeral build VM."},
                    },
                    "verification_test": "Confirm VM is absent/stopped outside active image builds.",
                }
            )
            continue

        name = cfg["name"]
        parent = cfg.get("node")

        if key == "router":
            hosts.append(
                {
                    "name": "router",
                    "hostname": name,
                    "category": "vyos_router_vm",
                    "os": "VyOS",
                    "placement": f"proxmox/{parent}",
                    "parent_hypervisor": parent,
                    "shared_kernel": False,
                    "owner": "aether",
                    "iac_files": ["config/vm.yml", "ansible/playbooks/home_router/site.yml"],
                    "telemetry_agent": "configure_otel.yml + vyos_exporter",
                    "cpu_profiling_policy": "Excluded (network router appliance image; monitor via VyOS/host metrics + hypervisor).",
                    "signals": {
                        "metrics": {"status": "expected", "path": "vyos_exporter + OTel host agent", "reason": ""},
                        "logs": {"status": "expected", "path": "OTel journal/syslog export -> ClickHouse", "reason": ""},
                        "traces": {"status": "unavailable", "path": "None", "reason": "L3/L4 router/firewall appliance; traffic observability via Zeek/Suricata span mirror on ids-stack."},
                        "profiles": {"status": "unavailable", "path": "Hypervisor CPU only (oracle)", "reason": "VyOS router appliance does not run guest eBPF profiler."},
                    },
                    "verification_test": HOST_CATEGORY_TESTS["vyos_router_vm"],
                }
            )
        elif key == "gitlab":
            hosts.append(
                {
                    "name": name,
                    "category": "fedora_kvm_vm",
                    "os": "Fedora Linux (KVM VM)",
                    "placement": f"proxmox/{parent}",
                    "parent_hypervisor": parent,
                    "shared_kernel": False,
                    "owner": "aether",
                    "iac_files": ["config/vm.yml", "tofu/home/gitlab.tf", "ansible/playbooks/gitlab/site.yml"],
                    "telemetry_agent": "Ansible vm_monitoring_agent + gitlab-stream exporter (:9095)",
                    "cpu_profiling_policy": "Independent guest kernel (eligible for guest-level host profiler in Track F).",
                    "signals": {
                        "metrics": {"status": "expected", "path": "vm_monitoring_agent hostmetrics + gitlab-stream (:9095)", "reason": ""},
                        "logs": {"status": "expected", "path": "vm_monitoring_agent journal/file logs -> ClickHouse", "reason": ""},
                        "traces": {"status": "partial", "path": "Home gateway Caddy boundary spans (Track C)", "reason": "GitLab Omnibus does not emit native OTLP traces; edge latency captured at home-gateway-stack."},
                        "profiles": {"status": "planned_guest_kernel", "path": "Independent KVM guest kernel (Track F candidate)", "reason": "Host eBPF profiler not yet rolled out to non-K8s KVM VMs."},
                    },
                    "verification_test": HOST_CATEGORY_TESTS["fedora_kvm_vm"],
                }
            )
        elif key in lxc_vm_keys:
            is_nix = name in nixos_hosts_dir or name in nixos_lxc_set
            os_label = "NixOS (Proxmox LXC, shared kernel)" if is_nix else "Fedora / PBS (Proxmox LXC, shared kernel)"
            iac_files = ["config/vm.yml"]
            if is_nix:
                iac_files.append(f"nix/hosts/{name}/default.nix")
            elif key == "backup_stack":
                iac_files.extend(["tofu/home/backup_stack.tf", "ansible/playbooks/backup_stack/site.yml"])
            agent = (
                "aether.otel-agent (nix/modules/otel-agent.nix)"
                if is_nix
                else "Ansible vm_monitoring_agent + aether-restic (:19100) + PBS exporter"
            )
            hosts.append(
                {
                    "name": name,
                    "category": "proxmox_lxc_shared_kernel",
                    "os": os_label,
                    "placement": f"proxmox/{parent}",
                    "parent_hypervisor": parent,
                    "shared_kernel": True,
                    "owner": "aether",
                    "iac_files": iac_files,
                    "telemetry_agent": agent,
                    "cpu_profiling_policy": (
                        f"NO DOUBLE SAMPLING: shares Linux kernel with Proxmox hypervisor '{parent}'. "
                        f"Never deploy an eBPF CPU profiler inside this LXC; profile exclusively on '{parent}'."
                    ),
                    "signals": {
                        "metrics": {"status": "expected", "path": agent, "reason": ""},
                        "logs": {"status": "expected", "path": f"{agent} (journald + app/audit JSON filelogs)", "reason": ""},
                        "traces": {
                            "status": "partial" if key in ("keycloak", "openbao", "seaweedfs") else "unavailable",
                            "path": "Home gateway boundary spans / caller client spans",
                            "reason": "Infrastructure LXC appliance (DNS, CA, Vault, NFS, PBS, IAM, S3, bastion, scanner) does not emit native OTLP traces.",
                        },
                        "profiles": {
                            "status": "excluded_shared_kernel",
                            "path": f"Profiled from parent Proxmox hypervisor '{parent}' only",
                            "reason": f"Shared-kernel Proxmox LXC on '{parent}' — running a second eBPF profiler inside the LXC would double-sample the host kernel.",
                        },
                    },
                    "verification_test": HOST_CATEGORY_TESTS["proxmox_lxc_shared_kernel"],
                }
            )
        else:
            # 7 NixOS KVM VMs
            nix_dir = "ids-stack" if key == "ids_stack" else name
            tf_map = {
                "home_gateway_stack": "tofu/home/home_gateway_stack_nix.tf",
                "ids_stack": "tofu/home/ids_stack.tf",
                "iot_management_stack": "tofu/home/iot_management_stack.tf",
                "management_stack": "tofu/home/management_stack.tf",
                "monitoring_stack": "tofu/home/monitoring_stack_nix.tf",
                "nix_builder": "tofu/home/nix_builder.tf",
                "build_stack": "tofu/home/build_stack.tf",
                "notifications_stack": "tofu/home/notifications_stack.tf",
            }
            iac_files = ["config/vm.yml", f"nix/hosts/{nix_dir}/default.nix"]
            if key in tf_map:
                iac_files.append(tf_map[key])

            extra_trace = {
                "status": "partial" if key == "home_gateway_stack" else "unavailable",
                "path": (
                    "Home Caddy tracing module -> local aether.otel-agent :4317 (default off until Track C rollout)"
                    if key == "home_gateway_stack"
                    else "None (infra/telemetry/build/IDS VM)"
                ),
                "reason": (
                    "Caddy tracing module and loopback OTLP receiver are present; export awaits Track C propagation/redaction verification."
                    if key == "home_gateway_stack"
                    else "Infrastructure KVM VM (central collector/ClickHouse, IDS, IoT, notifications, Nix builder, apply runner); no direct app server traces."
                ),
            }
            hosts.append(
                {
                    "name": name,
                    "category": "nixos_kvm_vm",
                    "os": "NixOS (KVM VM)",
                    "placement": f"proxmox/{parent}",
                    "parent_hypervisor": parent,
                    "shared_kernel": False,
                    "owner": "aether",
                    "iac_files": sorted(iac_files),
                    "telemetry_agent": (
                        "aether.otel-agent + central otel_collector pod + ClickHouse + Fleet"
                        if key == "monitoring_stack"
                        else "aether.otel-agent (nix/modules/otel-agent.nix)"
                    ),
                    "cpu_profiling_policy": "Independent guest Linux kernel (eligible for guest-level profiler in Track F; no shared-kernel overlap with hypervisor).",
                    "signals": {
                        "metrics": {"status": "expected", "path": "aether.otel-agent hostmetrics + Prometheus scrapes", "reason": ""},
                        "logs": {"status": "expected", "path": "aether.otel-agent journald + structured filelogs", "reason": ""},
                        "traces": extra_trace,
                        "profiles": {
                            "status": "planned_guest_kernel",
                            "path": "Independent KVM guest kernel (Track F candidate)",
                            "reason": "Host eBPF profiler not yet rolled out to non-K8s NixOS KVM VMs.",
                        },
                    },
                    "verification_test": HOST_CATEGORY_TESTS["nixos_kvm_vm"],
                }
            )

    # 3. 4 Cloud VMs (link, vigilant, rama, morpheus)
    cloud_vms = [
        {
            "name": "link",
            "category": "cloud_vm",
            "os": "Amazon Linux / Linux (AWS EC2)",
            "placement": "aws/us-east-1",
            "parent_hypervisor": None,
            "shared_kernel": False,
            "owner": "aether",
            "iac_files": ["tofu/aws/public-gateway.tf", "ansible/playbooks/public_gateway_stack/site.yml"],
            "telemetry_agent": "site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + journal gateway + public Caddy",
            "cpu_profiling_policy": "Cloud VM with independent kernel; profiling optional (Track F) after edge tracing.",
            "signals": {
                "metrics": {"status": "expected", "path": "node_exporter + wireguard_exporter scraped over WireGuard", "reason": ""},
                "logs": {"status": "expected", "path": "journal gateway + public Caddy access logs -> monitoring-stack", "reason": ""},
                "traces": {"status": "planned", "path": "Public Caddy edge tracing (Track C: strip untrusted traceparent/baggage, mint trusted root)", "reason": "Tracing defaults off on public Caddy until Track C verifies module, receiver, header stripping, and sanitization."},
                "profiles": {"status": "unavailable", "path": "None", "reason": "Offsite small cloud gateway VM; host eBPF profiler not deployed over WAN."},
            },
            "verification_test": HOST_CATEGORY_TESTS["cloud_vm"],
        },
        {
            "name": "vigilant",
            "category": "cloud_vm",
            "os": "Debian 12 (GCP e2-micro)",
            "placement": "gcp/us-central1-a",
            "parent_hypervisor": None,
            "shared_kernel": False,
            "owner": "aether",
            "iac_files": ["tofu/google/uptime-monitor.tf", "ansible/playbooks/uptime_monitor_stack/site.yml"],
            "telemetry_agent": "site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + journal gateway (:19531)",
            "cpu_profiling_policy": "Excluded (tiny e2-micro external uptime probe; eBPF overhead unjustified).",
            "signals": {
                "metrics": {"status": "expected", "path": "node_exporter + wireguard_exporter scraped over WireGuard", "reason": ""},
                "logs": {"status": "expected", "path": "systemd-journal-gatewayd (:19531) over WireGuard", "reason": ""},
                "traces": {"status": "unavailable", "path": "None", "reason": "External synthetic uptime monitor host; no application server request path."},
                "profiles": {"status": "unavailable", "path": "None", "reason": "GCP Free-Tier e2-micro VM; CPU profiler excluded due to resource budget."},
            },
            "verification_test": HOST_CATEGORY_TESTS["cloud_vm"],
        },
        {
            "name": "rama",
            "category": "cloud_vm",
            "os": "Ubuntu ARM64 (OCI VM.Standard.A1.Flex)",
            "placement": "oci/ca-toronto-1",
            "parent_hypervisor": None,
            "shared_kernel": False,
            "owner": "aether",
            "iac_files": ["tofu/oci/main.tf", "ansible/playbooks/oci_dns_stack/site.yml"],
            "telemetry_agent": "site_metrics_exporters (node_exporter + wireguard_exporter over WireGuard) + Technitium DNS",
            "cpu_profiling_policy": "Independent ARM64 cloud VM; host eBPF profiler deferred to Track F.",
            "signals": {
                "metrics": {"status": "expected", "path": "node_exporter + wireguard_exporter scraped over WireGuard", "reason": ""},
                "logs": {"status": "expected", "path": "journal gateway over WireGuard", "reason": ""},
                "traces": {"status": "unavailable", "path": "None", "reason": "Offsite DNS/workhorse VM; no HTTP/gRPC app server tracing path."},
                "profiles": {"status": "unavailable", "path": "None", "reason": "Offsite cloud VM; eBPF profiling not shipped over WAN."},
            },
            "verification_test": HOST_CATEGORY_TESTS["cloud_vm"],
        },
        {
            "name": "morpheus",
            "category": "cloud_vm_airgapped",
            "os": "NixOS ARM64 (OCI VM.Standard.A1.Flex)",
            "placement": "oci/ca-toronto-1 (isolated VCN, 0-inbound)",
            "parent_hypervisor": None,
            "shared_kernel": False,
            "owner": "metatron",
            "iac_files": ["tofu/oci/morpheus.tf", "nix/hosts/morpheus/default.nix"],
            "telemetry_agent": "EXPLICIT AIRGAP EXCLUSION — zero SSH, zero WireGuard, zero Tailscale, zero home credentials, 0 inbound ports.",
            "cpu_profiling_policy": "STRICTLY EXCLUDED (airgapped outside-in security vantage; must NEVER connect to central OTel or ClickHouse).",
            "signals": {
                "metrics": {"status": "excluded_airgap", "path": "Out-of-band signed JSON sweep bundles in OCI metatron-morpheus-out", "reason": "Deliberate security airgap (zero home credentials, zero WireGuard/Tailscale); cannot push to central OTel."},
                "logs": {"status": "excluded_airgap", "path": "Out-of-band signed JSON sweep bundles in OCI metatron-morpheus-out", "reason": "Deliberate security airgap; local journal never leaves the isolated VCN."},
                "traces": {"status": "excluded_airgap", "path": "None (outside-in probes only)", "reason": "Deliberate security airgap; probes external public surfaces only."},
                "profiles": {"status": "excluded_airgap", "path": "None", "reason": "Deliberate security airgap; zero central telemetry connectivity permitted."},
            },
            "verification_test": HOST_CATEGORY_TESTS["cloud_vm_airgapped"],
        },
    ]
    hosts.extend(cloud_vms)

    # Also account for nix/hosts/metatron-vantage if present (test/fixture harness, not a live VM)
    if "metatron-vantage" in nixos_hosts_dir:
        hosts.append(
            {
                "name": "metatron-vantage",
                "category": "ephemeral_builder_vm",
                "os": "NixOS LXC test harness (not a production host)",
                "placement": "test-harness",
                "parent_hypervisor": None,
                "shared_kernel": True,
                "owner": "metatron",
                "iac_files": ["nix/hosts/metatron-vantage/default.nix"],
                "telemetry_agent": "None (offline nuclei/HTTP fixture harness)",
                "cpu_profiling_policy": "Excluded (non-production test harness).",
                "signals": {
                    "metrics": {"status": "unavailable", "path": "None", "reason": "Offline security test fixture harness, not a live production host."},
                    "logs": {"status": "unavailable", "path": "None", "reason": "Offline test fixture harness."},
                    "traces": {"status": "unavailable", "path": "None", "reason": "Offline test fixture harness."},
                    "profiles": {"status": "unavailable", "path": "None", "reason": "Offline test fixture harness."},
                },
                "verification_test": "Offline NixOS evaluation check only.",
            }
        )

    hosts.sort(key=lambda h: (h["category"], h["name"]))
    host_stats = {
        "total_hosts": len(hosts),
        "by_category": dict(sorted(Counter(h["category"] for h in hosts).items())),
    }
    return hosts, host_stats


def render_inventory_markdown(inventory: dict[str, Any]) -> str:
    summary = inventory["summary"]
    k8s = inventory["kubernetes_workloads"]
    hosts = inventory["non_k8s_hosts"]
    unowned = inventory["newly_discovered_or_unowned"]
    exclusions = inventory["native_sdk_exclusion_list"]

    k_cats = summary["kubernetes"]["by_category"]
    h_cats = summary["non_k8s_hosts"]["by_category"]

    lines: list[str] = [
        "# Aether Fleet Observability Inventory & Ownership Matrix",
        "",
        "> **Generated deterministically** by `scripts/generate-observability-inventory.py` from live Kubernetes controllers/pods, `config/vm.yml`, `ansible/inventory/hosts.yml`, `tofu/k8s-platform/`, `tofu/k8s-apps/`, and `nix/hosts/`.",
        "> Machine-readable catalog: [`config/observability-inventory.yaml`](../config/observability-inventory.yaml). Reproducible four-signal coverage census: `scripts/otel-fleet-census.py`.",
        "",
        "## Fleet Summary",
        "",
        "| Domain | Count | Breakdown |",
        "| --- | ---: | --- |",
        f"| Kubernetes live workloads | {summary['kubernetes']['total_workloads']} | "
        f"{summary['kubernetes']['deployments']} Deployments, {summary['kubernetes']['statefulsets']} StatefulSets, "
        f"{summary['kubernetes']['daemonsets']} DaemonSets, {summary['kubernetes']['cronjobs']} CronJobs, "
        f"{summary['kubernetes']['cnpg_clusters']} CNPG Clusters, {summary['kubernetes']['static_pod_groups']} StaticPod groups, "
        f"{summary['kubernetes']['vcluster_synced_workloads']} vCluster synced workloads |",
        f"| Kubernetes running pods | {summary['kubernetes']['running_pods_total']} | "
        f"Across {summary['kubernetes']['live_namespaces']} namespaces ({summary['kubernetes']['kata_running_pods']} Kata microVM pods, {summary['kubernetes']['vcluster_running_pods']} `vc-seven30` pods) |",
        f"| Native OTel SDK workloads (OBI/Operator excluded) | {summary['kubernetes']['native_sdk_count']} | Total OBI/Operator excluded workloads: {summary['kubernetes']['obi_excluded_count']} |",
        f"| Non-K8s & node hosts | {summary['non_k8s_hosts']['total_hosts']} | "
        f"{h_cats.get('proxmox_hypervisor', 0)} Proxmox hypervisors, "
        f"{h_cats.get('proxmox_lxc_shared_kernel', 0)} shared-kernel LXCs, "
        f"{h_cats.get('nixos_kvm_vm', 0)} NixOS KVM VMs, "
        f"{h_cats.get('fedora_kvm_vm', 0)} Fedora KVM VM (`gitlab`), "
        f"{h_cats.get('vyos_router_vm', 0)} VyOS router (`router`), "
        f"{h_cats.get('cloud_vm', 0) + h_cats.get('cloud_vm_airgapped', 0)} Cloud VMs (incl. `morpheus` airgap), "
        f"{h_cats.get('talos_k8s_node', 0)} Talos K8s nodes, "
        f"{h_cats.get('ephemeral_builder_vm', 0)} ephemeral/harness entries |",
        f"| Newly discovered / guest / dynamic / unowned items | {summary['kubernetes']['unowned_or_dynamic_count']} | Tracked explicitly in dedicated section below |",
        "",
        "## Identity & Correlation Contract",
        "",
        "Every instrumented logical service in Aether must emit bounded, standard OpenTelemetry resource attributes:",
        "",
        "- **Logical identity:** `deployment.environment.name` (`homelab` / `cloud`), `service.namespace` (logical domain, distinct from `k8s.namespace.name`), `service.name` (stable logical service), `service.version` (git SHA / release tag), `service.instance.id` (immutable instance/pod UID).",
        "- **Execution identity (collector-enriched):** `k8s.cluster.name`, `k8s.node.name`, `k8s.namespace.name`, owner kind/name (`k8s.deployment.name` / `statefulset` / `daemonset` / `cronjob`), `k8s.pod.uid`, `k8s.container.name`, `container.id` (runtime prefix stripped), `container.image.digest`, or `host.name` + `cloud.region` outside Kubernetes.",
        "- **Privacy & cardinality rules:** Never emit customer identifiers, raw URLs with query strings, auth headers, credentials, prompt text, request bodies, or SQL literals in span/log/metric attributes. Keep one log ingestion route per stream.",
        "",
        "## Signal Expectations & Reasons for Unavailable Signals by Category",
        "",
        "| Category | Count | Metrics | Logs | Traces | Profiles (CPU) | Unavailable / Partial Signal Rationale |",
        "| --- | ---: | --- | --- | --- | --- | --- |",
        f"| First-party apps (`first_party_app`) | {k_cats.get('first_party_app', 0)} | Expected | Expected | Native SDK (or Track E gap) | Expected (19 Hz eBPF) | Apps without native OTLP today are tracked for Track E native SDK adoption rather than blind sidecar injection. |",
        f"| Third-party apps (`third_party_app`) | {k_cats.get('third_party_app', 0)} | Expected | Expected | Gateway + Track D OBI/Operator (or native SDK) | Expected (19 Hz eBPF) | Uninstrumented third-party apps lack native spans until Track C edge spans and Track D OBI/Operator rollout. |",
        f"| Databases & appliances (`database_or_appliance`) | {k_cats.get('database_or_appliance', 0)} | Expected | Expected | **Unavailable** (caller client spans only) | Expected (19 Hz eBPF) | Postgres, Redis, MongoDB, Meilisearch, NATS, BuildKit, ClamAV do not emit server traces; trace latency from callers. |",
        f"| Platform controllers (`platform_controller`) | {k_cats.get('platform_controller', 0)} | Expected | Expected | **Unavailable** (unless native SDK) | Expected (19 Hz eBPF) | Core K8s control plane & operators excluded from auto-injection to preserve cluster stability. |",
        f"| DaemonSet agents (`daemonset_agent`) | {k_cats.get('daemonset_agent', 0)} | Expected | Expected | **Unavailable** | Expected (19 Hz eBPF) | Node CNI/CSI/GPU/telemetry daemons have no user RPC boundary and must never self-trace into a feedback loop. |",
        f"| CronJobs (`cronjob_batch`) | {k_cats.get('cronjob_batch', 0)} | Expected | Expected | **Unavailable** (optional OTLP batch root) | **Partial** | Scheduled batch jobs have no inbound HTTP server spans and short runs may complete between 19 Hz sampling ticks. |",
        f"| Kata microVM guests (`kata_microvm_guest`) | {k_cats.get('kata_microvm_guest', 0)} | Expected | Expected | **Partial** (guest-local SDK only) | **Unavailable** (host hypervisor only) | Kata isolates guest kernel/stacks; host eBPF sees `cloud-hypervisor` / `containerd-shim-kata-v2` only (classified as `kata_hypervisor`), never guest-internal stacks. |",
        f"| vCluster tenant (`vcluster_tenant`) | {k_cats.get('vcluster_tenant', 0)} | Expected (host) | Expected (host) | **Partial** (tenant `otel-gateway`) | Expected (host eBPF) | Host cluster observes infra signals only and never mutates tenant pods inside `vc-seven30`. |",
        f"| Dynamic / ephemeral (`dynamic_or_ephemeral`) | {k_cats.get('dynamic_or_ephemeral', 0)} | Expected | Expected | **Unavailable** | Expected while running | CI jobs and interactive sessions are lifecycle-traced by their parent controller and archived in census history on exit. |",
        "",
        "## Native SDK Exclusion List (Do NOT Inject OBI or OTel Operator)",
        "",
        "Choose **one** primary trace producer per application boundary. The following workloads already run native OpenTelemetry SDKs (verified from live OTLP exports, pod `OTEL_EXPORTER_OTLP_*` configuration, and IaC) and MUST be excluded from OBI and OTel Operator auto-instrumentation to prevent duplicate spans and broken parentage:",
        "",
        "| Namespace | Workload | Kind | Language | SDK / Evidence |",
        "| --- | --- | --- | --- | --- |",
    ]
    for ex in exclusions:
        lines.append(
            f"| `{ex['k8s_namespace']}` | `{ex['name']}` | `{ex['kind']}` | `{ex['language']}` | {ex['sdk']} — {ex['evidence']} |"
        )

    lines.extend(
        [
            "",
            "## Non-Kubernetes Hosts & Execution Environments",
            "",
            "### Critical Profiling & Security Boundary Rules",
            "",
            "1. **Shared-Kernel Proxmox LXCs — NO DOUBLE SAMPLING:** All 10 Proxmox LXCs (`adguard`, `adguard-secondary`, `backup-stack`, `bastion`, `estate-scanner`, `keycloak`, `network-file-server`, `openbao`, `seaweedfs`, `step-ca`) share the Linux kernel of their parent Proxmox hypervisor (`oracle`, `trinity`, `smith`, or `neo`). CPU profiling MUST run exclusively at the hypervisor kernel level (Track F) — **never** deploy a second eBPF profiler inside an LXC.",
            "2. **Kata MicroVM Guests — Hypervisor vs Guest Accounting:** Kata pods (`runtimeClassName: kata-reclaim`) execute inside isolated `cloud-hypervisor` VMs. Host `otel-profiler` samples are classified as `kata_hypervisor` (host VMM overhead), not guest-internal CPU stacks. Guest-internal traces/logs require guest-local OTLP instrumentation (e.g. `daimyo-molecule`, `daimyo-sidecar`).",
            "3. **`morpheus` Cloud Vantage — Strict Airgap Exclusion:** `morpheus` (`tofu/oci/morpheus.tf`, `nix/hosts/morpheus/default.nix`) is a stateless 0-inbound OCI security vantage with zero SSH, zero WireGuard, zero Tailscale, and zero home credentials. It MUST NEVER be connected to central OTel or ClickHouse; its sole telemetry output is signed JSON bundles written to `metatron-morpheus-out`.",
            "",
            "| Host | Category | OS / Runtime | Placement | Shared Kernel | Telemetry Agent | Metrics | Logs | Traces | Profiles |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
        ]
    )
    for h in hosts:
        sig = h["signals"]
        sk = f"Yes (`{h['parent_hypervisor']}`)" if h["shared_kernel"] and h["parent_hypervisor"] else ("Yes" if h["shared_kernel"] else "No")
        lines.append(
            f"| `{h['name']}` | `{h['category']}` | {h['os']} | `{h['placement']}` | {sk} | "
            f"{h['telemetry_agent']} | `{sig['metrics']['status']}` | `{sig['logs']['status']}` | "
            f"`{sig['traces']['status']}` | `{sig['profiles']['status']}` |"
        )

    lines.extend(
        [
            "",
            "## Kubernetes Workload Ownership Matrix",
            "",
        ]
    )

    category_titles = [
        ("first_party_app", "First-Party Applications"),
        ("third_party_app", "Third-Party Applications"),
        ("database_or_appliance", "Databases & Stateful Appliances"),
        ("kata_microvm_guest", "Kata MicroVM Guests (`kata-reclaim`)"),
        ("vcluster_tenant", "vCluster Tenant Workloads (`vc-seven30`)"),
        ("cronjob_batch", "CronJobs & Scheduled Batch Workloads"),
        ("daemonset_agent", "DaemonSets & Node Agents"),
        ("platform_controller", "Platform Controllers & Control Plane"),
        ("dynamic_or_ephemeral", "Dynamic & Ephemeral Runtime Workloads"),
    ]

    by_cat: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for w in k8s:
        by_cat[w["category"]].append(w)

    for cat_key, title in category_titles:
        items = by_cat.get(cat_key, [])
        lines.extend(
            [
                f"### {title} ({len(items)})",
                "",
                "| Namespace | Kind | Workload | Owner / Stack | Running Pods | Native SDK | OBI Excl. | M / L / T / P | IaC Owner |",
                "| --- | --- | --- | --- | ---: | --- | --- | --- | --- |",
            ]
        )
        for w in items:
            s = w["signals"]
            mltp = "/".join(
                {
                    "expected": "E",
                    "partial": "P",
                    "gap": "G",
                    "unavailable": "U",
                }.get(s[k]["status"], "?")
                for k in ("metrics", "logs", "traces", "profiles")
            )
            iac = ", ".join(f"`{f}`" for f in w["iac_files"][:2]) if w["iac_files"] else "`unowned`"
            lines.append(
                f"| `{w['k8s_namespace']}` | `{w['kind']}` | `{w['name']}` | `{w['owner']}` (`{w['iac_stack']}`) | "
                f"{w['running_pods']} | {'Yes' if w['native_sdk'] else 'No'} | "
                f"{'Yes' if w['obi_operator_excluded'] else 'No'} | `{mltp}` | {iac} |"
            )
        lines.append("")

    lines.extend(
        [
            "_Signal shorthand (`M/L/T/P` = Metrics/Logs/Traces/Profiles): `E` = Expected, `P` = Partial, `G` = Gap (planned), `U` = Unavailable by design (see category rationale and `config/observability-inventory.yaml`)._",
            "",
            "## Newly Discovered, Legacy, Guest, & Unowned Workloads",
            "",
            "Workloads running in the cluster without a dedicated Aether `tofu/k8s-platform/` or `tofu/k8s-apps/` workload manifest (including legacy namespaces pending teardown, guest client sites, and ephemeral/dynamic pods):",
            "",
            "| Namespace | Kind | Workload | Owner | Tier | Running Pods | Classification Reason |",
            "| --- | --- | --- | --- | --- | ---: | --- |",
        ]
    )
    for u in unowned:
        lines.append(
            f"| `{u['k8s_namespace']}` | `{u['kind']}` | `{u['name']}` | `{u['owner']}` | `{u['tier']}` | "
            f"{u['running_pods']} | {u['reason']} |"
        )

    lines.extend(
        [
            "",
            "## Repeatable Verification Tests per Category",
            "",
            "### Kubernetes Categories",
            "",
            "| Category | Repeatable Verification Test |",
            "| --- | --- |",
        ]
    )
    for cat_key, test_desc in sorted(CATEGORY_TESTS.items()):
        lines.append(f"| `{cat_key}` | {test_desc} |")

    lines.extend(
        [
            "",
            "### Non-Kubernetes Host Categories",
            "",
            "| Host Category | Repeatable Verification Test |",
            "| --- | --- |",
        ]
    )
    for cat_key, test_desc in sorted(HOST_CATEGORY_TESTS.items()):
        lines.append(f"| `{cat_key}` | {test_desc} |")

    lines.extend(
        [
            "",
            "### Regenerating This Inventory & Running the Census",
            "",
            "```sh",
            "nix develop --command python3 scripts/generate-observability-inventory.py",
            "nix develop --command python3 scripts/otel-fleet-census.py --window-minutes 60",
            "```",
            "",
        ]
    )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate Aether fleet observability inventory YAML and Markdown"
    )
    parser.add_argument(
        "--yaml-out",
        default=str(REPO_ROOT / "config/observability-inventory.yaml"),
        help="Path for machine-readable YAML inventory",
    )
    parser.add_argument(
        "--md-out",
        default=str(REPO_ROOT / "docs/observability-inventory.md"),
        help="Path for operator-readable Markdown inventory",
    )
    args = parser.parse_args(argv)

    contracts = parse_namespace_contracts(REPO_ROOT)
    ns_to_tf, stem_to_tf, otlp_files = map_namespaces_to_tf(REPO_ROOT)
    k8s_workloads, unowned, k8s_stats = build_k8s_inventory(
        REPO_ROOT, contracts, ns_to_tf, stem_to_tf
    )
    non_k8s_hosts, host_stats = build_non_k8s_host_inventory(REPO_ROOT)

    native_sdk_exclusion_list = sorted(
        [
            {
                "k8s_namespace": w["k8s_namespace"],
                "kind": w["kind"],
                "name": w["name"],
                "language": (w["native_sdk_details"] or {}).get("language", "unknown"),
                "sdk": (w["native_sdk_details"] or {}).get("sdk", "opentelemetry"),
                "evidence": (w["native_sdk_details"] or {}).get("evidence", ""),
            }
            for w in k8s_workloads
            if w["native_sdk"]
        ],
        key=lambda x: (x["k8s_namespace"], x["name"], x["kind"]),
    )

    inventory = {
        "schema_version": 1,
        "generator": "scripts/generate-observability-inventory.py",
        "identity_contract": {
            "required_logical_attributes": [
                "deployment.environment.name",
                "service.namespace",
                "service.name",
                "service.version",
                "service.instance.id",
            ],
            "required_k8s_attributes": [
                "k8s.cluster.name",
                "k8s.node.name",
                "k8s.namespace.name",
                "k8s.pod.uid",
                "k8s.container.name",
                "container.id",
                "container.image.digest",
            ],
            "required_host_attributes": [
                "host.name",
                "cloud.provider",
                "cloud.region",
            ],
            "disallowed_attributes": [
                "customer_id",
                "raw_url_with_query",
                "authorization_headers",
                "credentials",
                "llm_prompt_text",
                "request_body",
                "sql_literals",
            ],
        },
        "profiling_and_security_rules": {
            "shared_kernel_lxc_no_double_sampling": (
                "Proxmox LXCs share their parent hypervisor Linux kernel. Never run an eBPF CPU profiler inside an LXC; "
                "profile exclusively on the parent Proxmox hypervisor."
            ),
            "kata_microvm_accounting": (
                "Host eBPF profiling on Kata nodes observes cloud-hypervisor and containerd-shim-kata-v2 only "
                "(classified as kata_hypervisor), never guest-internal CPU stacks."
            ),
            "morpheus_airgap_exclusion": (
                "morpheus (OCI ca-toronto-1) is an airgapped 0-inbound security vantage with zero home credentials "
                "and zero WireGuard/Tailscale connectivity; strictly excluded from central OTel and ClickHouse."
            ),
        },
        "summary": {
            "kubernetes": k8s_stats,
            "non_k8s_hosts": host_stats,
            "otlp_configured_iac_files": sorted(otlp_files),
        },
        "native_sdk_exclusion_list": native_sdk_exclusion_list,
        "newly_discovered_or_unowned": unowned,
        "non_k8s_hosts": non_k8s_hosts,
        "kubernetes_workloads": k8s_workloads,
    }

    yaml_path = Path(args.yaml_out)
    yaml_path.parent.mkdir(parents=True, exist_ok=True)
    yaml_path.write_text(
        yaml.safe_dump(inventory, sort_keys=True, width=120, allow_unicode=True),
        encoding="utf-8",
    )

    md_path = Path(args.md_out)
    md_path.parent.mkdir(parents=True, exist_ok=True)
    md_path.write_text(render_inventory_markdown(inventory), encoding="utf-8")

    print(
        json.dumps(
            {
                "yaml_out": str(yaml_path),
                "md_out": str(md_path),
                "summary": inventory["summary"],
                "native_sdk_exclusions": len(native_sdk_exclusion_list),
            },
            indent=2,
            sort_keys=True,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
