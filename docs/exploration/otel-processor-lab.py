"""Exercise the pinned Contrib processors with synthetic OTLP and no network.

Run from the Aether repo with nix develop --command python3 docs/exploration/otel-processor-lab.py.
Requires the Contrib 0.167.0 image in the local Docker cache.
"""
from collections import Counter
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import time

IMAGE = "otel/opentelemetry-collector-contrib:0.167.0"
BRANCHES = {
    "rolling_span_latency": {
        "warmup_count": 30, "max_baselines": 128, "min_stddev": "1ms",
        "span_kinds": ["SERVER"], "slow_threshold": 3, "very_slow_threshold": 4,
    },
    "isolation_forest": {
        "mode": "enrich", "features": {"traces": ["duration", "error"]},
        "forest_size": 64, "min_samples": 256, "subsample_size": 128,
    },
    "span_pruning": {"min_spans_to_aggregate": 5, "max_parent_depth": 0},
    "adaptive_tail_sampling": {
        "trace_timeout": "2s", "decision_delay": "100ms",
        "num_traces": 5000, "span_limit": 10000,
        "rules": [
            {"name": "errors", "conditions": ["span.status.code == 2"],
             "sampler": {"type": "always_sample"}},
            {"name": "rest", "sampler": {
                "type": "adaptive_percentage", "goal_percentage": 20,
                "adjustment_interval": "1s",
                "fingerprint_attributes": ['resource.attributes["service.name"]'],
            }},
        ],
    },
}
# Each branch sees the same unmodified input. The final branch adds latency protection.
BRANCHES["adaptive_tail_sampling/guarded"] = deepcopy(BRANCHES["adaptive_tail_sampling"])
BRANCHES["adaptive_tail_sampling/guarded"]["rules"].insert(1, {
    "name": "latency", "conditions": ['span.attributes["latency.category"] == "very_slow"'],
    "sampler": {"type": "always_sample"},
})


def label(key):
    return key.replace("/", "_")


def ident(seed, width):
    return hashlib.sha256(str(seed).encode()).hexdigest()[:width]


def fixture():
    base = time.time_ns() - 90_000_000_000
    spans = []

    def add(index, ms, child=0, error=False):
        at = base + index * 50_000_000 + child * 1_000_000
        span = {
            "traceId": ident(index, 32), "spanId": ident((index, child), 16),
            "name": "lookup" if child else "GET /test", "kind": 3 if child else 2,
            "startTimeUnixNano": str(at), "endTimeUnixNano": str(at + ms * 1_000_000),
            "status": {"code": 2 if error else 0},
        }
        if child:
            span["parentSpanId"] = ident((index, 0), 16)
        spans.append(span)

    for i in range(1200):
        add(i, 10 + i % 4)
    add(1200, 1000)
    for i in range(1201, 1211):
        add(i, 11, error=True)
    add(1211, 12)
    for i in range(1, 9):
        add(1211, 1, child=i)
    return spans


def config():
    conf = {
        "receivers": {"otlp_json_file": {"include": ["/input/traces.json"], "start_at": "beginning"}},
        "processors": BRANCHES, "exporters": {},
        "service": {"pipelines": {}, "telemetry": {"metrics": {"level": "none"}}},
    }
    for key in BRANCHES:
        conf["exporters"]["file/" + label(key)] = {
            "path": "/output/" + label(key), "flush_interval": "100ms",
        }
        chain = ["rolling_span_latency", key] if key.endswith("/guarded") else [key]
        conf["service"]["pipelines"]["traces/" + label(key)] = {
            "receivers": ["otlp_json_file"], "processors": chain, "exporters": ["file/" + label(key)],
        }
    return conf


def docker(*argv):
    return subprocess.check_output(["docker", *argv], text=True).strip()


def validate_metadata_paths():
    """Parse only. No connection to either Kubernetes or an OpAMP server."""
    config_only = {
        "extensions": {"opamp": {
            "server": {"ws": {"endpoint": "wss://example.invalid:4320/v1/opamp"}},
            "capabilities": {"reports_effective_config": False, "reports_health": True,
                             "reports_available_components": True, "accepts_restart_command": False},
            "reports_raw_config": False,
        }},
        "receivers": {"k8s_cluster": {"metadata_collection_interval": "5m"}},
        "exporters": {"debug": {}},
        "service": {"extensions": ["opamp"], "pipelines": {
            key: {"receivers": ["k8s_cluster"], "exporters": ["debug"]}
            for key in ("logs/entity_events", "metrics/kube")
        }},
    }
    docker("run", "--rm", "--network=none", "--pull=never", "--cap-drop=ALL", "--read-only",
           "-e", "OTEL_TEST=" + json.dumps(config_only), IMAGE, "validate", "--config=env:OTEL_TEST")
    print("Entity and OpAMP configuration accepted")


def run(spans):
    resource = {"attributes": [{"key": "service.name", "value": {"stringValue": "fixture"}}]}
    payload = {"resourceSpans": [{"resource": resource, "scopeSpans": [{"spans": spans}]}]}
    with TemporaryDirectory(dir=Path.cwd()) as d:
        path = Path(d)
        src, out = path / "input", path / "output"
        src.mkdir()
        out.mkdir()
        (src / "traces.json").write_text(json.dumps(payload) + "\n")
        (src / "config.yaml").write_text(json.dumps(config()))
        options = ["--pull=never", "--network=none", "--cap-drop=ALL", "--read-only",
                   "--security-opt=no-new-privileges", "--user", f"{out.stat().st_uid}:{out.stat().st_gid}",
                   "-v", f"{src}:/input:ro", "-v", f"{out}:/output", IMAGE]
        docker("run", "--rm", *options, "validate", "--config=/input/config.yaml")
        cid = docker("run", "-d", *options, "--config=/input/config.yaml")
        try:
            time.sleep(6)
            if docker("inspect", "-f", "{{.State.Running}}", cid) != "true":
                raise RuntimeError("Collector exited early")
            docker("stop", "-t", "8", cid)
            if docker("inspect", "-f", "{{.State.ExitCode}}", cid) != "0":
                raise RuntimeError("Collector shutdown failed")
            results = {}
            for key in BRANCHES:
                rows = (out / label(key)).read_text().splitlines()
                results[key] = [s for line in rows for r in json.loads(line)["resourceSpans"]
                                for scope in r["scopeSpans"] for s in scope.get("spans", [])]
                if not results[key]:
                    raise RuntimeError(f"No spans from {key}")
            return results
        except Exception:
            print(docker("logs", cid)[-1600:])
            raise
        finally:
            docker("rm", "-f", cid)


def attr(span, key):
    for a in span.get("attributes", []):
        if a["key"] == key:
            return next(iter(a["value"].values()))
    return None


def flagged_forest(span):
    return str(attr(span, "anomaly.is_anomaly")).lower() == "true"


def flagged_rolling(span):
    return attr(span, "latency.category") in ("slow", "very_slow")


def rate(hits, total):
    return hits / total if total else None


def score_detectors(forest_rows, rolling_rows, stall_traces, error_traces):
    """Score emitted spans: false positives on regular traffic, recall on known stall and errors.

    Report only. Isolation Forest output is stochastic, so nothing here is asserted.
    """
    stall, errors = set(stall_traces), set(error_traces)
    result = {}
    for name, rows, flagged in (("isolation_forest", forest_rows, flagged_forest),
                                ("rolling_span_latency", rolling_rows, flagged_rolling)):
        groups = {"regular": [], "stall": [], "errors": []}
        for s in rows:
            tid = s["traceId"]
            groups["stall" if tid in stall else "errors" if tid in errors else "regular"].append(flagged(s))
        result[name] = {
            "regular_spans": len(groups["regular"]),
            "false_positives": sum(groups["regular"]),
            "false_positive_rate": rate(sum(groups["regular"]), len(groups["regular"])),
            "stall_recall": rate(sum(groups["stall"]), len(groups["stall"])),
            "error_recall": rate(sum(groups["errors"]), len(groups["errors"])),
        }
    return result


def main():
    print("Image", docker("image", "inspect", IMAGE, "--format", "{{.Id}}"))
    validate_metadata_paths()
    original = fixture()
    out = run(original)
    print("Input spans", len(original))
    for key, rows in out.items():
        slow = next((s for s in rows if s["traceId"] == ident(1200, 32)), None)
        print(key, len(rows), "spans")
        if key == "rolling_span_latency":
            print(Counter(attr(s, "latency.category") for s in rows))
            print("1s stall", attr(slow, "latency.category"))
            assert attr(slow, "latency.category") == "very_slow"
        elif key == "isolation_forest":
            print(Counter(attr(s, "anomaly.is_anomaly") for s in rows))
            print("1s stall", attr(slow, "anomaly.is_anomaly"), attr(slow, "anomaly.isolation_score"))
            assert len(rows) == len(original) and attr(slow, "anomaly.isolation_score") is not None
        elif key.startswith("adaptive_tail_sampling"):
            print("Retained errors", sum(s.get("status", {}).get("code") == 2 for s in rows))
            print("Retained 1s stall", slow is not None)
            assert sum(s.get("status", {}).get("code") == 2 for s in rows) == 10
            if key.endswith("/guarded"):
                assert slow and attr(slow, "otelcol.processor.adaptive_tail_sampling.rule") == "latency"
        elif key == "span_pruning":
            children = [s for s in rows if s["name"] == "lookup"]
            old = {s["spanId"] for s in original if s["name"] == "lookup"}
            assert len(children) == 1 and children[0]["spanId"] not in old
            print("Output children", len(children), "original child IDs", len(old & {s["spanId"] for s in children}))
    scores = score_detectors(
        out["isolation_forest"], out["rolling_span_latency"], {ident(1200, 32)},
        {ident(i, 32) for i in range(1201, 1211)})
    print("Detector scores (informational)", json.dumps(scores, sort_keys=True))


if __name__ == "__main__":
    main()
