"""Bounded kubelet CPU capture for the Talos kernel/user CPU alert."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

CONTEXT = "admin@aether-k8s"
ROOT = Path(__file__).resolve().parents[1]

# The file receiver polls. Wait for its first complete JSON record, then stop
# well before the next poll. No network or cluster credentials in this container.
CONFIG = """receivers:
  pprof:
    file:
      include: /input/kubelet.pprof
      initial_delay: 1s
      collection_interval: 1h
exporters:
  file:
    path: /output/profile.json
    flush_interval: 1s
service:
  pipelines:
    profiles:
      receivers: [pprof]
      exporters: [file]
"""


def convert(raw, directory):
    image = (ROOT / "config/otel-collector-image.txt").read_text().strip()
    with tempfile.TemporaryDirectory(dir=directory) as work:
        source = Path(work) / "input"
        output = Path(work) / "output"
        source.mkdir()
        output.mkdir()
        (source / "kubelet.pprof").write_bytes(raw)
        (source / "collector.yaml").write_text(CONFIG)
        container = subprocess.check_output([
            "docker", "run", "-d", "--network=none", "--read-only",
            "--user", f"{os.getuid()}:{os.getgid()}",
            "-v", f"{source}:/input:ro", "-v", f"{output}:/output",
            image, "--config=/input/collector.yaml", "--feature-gates=+service.profilesSupport",
        ], text=True).strip()
        try:
            profile = output / "profile.json"
            for _ in range(60):
                time.sleep(0.25)
                if profile.exists():
                    record = profile.read_bytes()
                    if record.endswith(b"\n"):
                        return json.loads(record)
            subprocess.run(["docker", "logs", "--tail=12", container])
            raise RuntimeError("Collector produced no complete profile in 15 seconds")
        finally:
            subprocess.run(["docker", "rm", "-f", container], stdout=subprocess.DEVNULL, check=True)


def summarize(data, node):
    """Count a recursive function once per stack. Ignore the parallel count profile."""
    d = data["dictionary"]
    strings = d["stringTable"]
    cumulative = Counter()
    total = 0
    for resource in data["resourceProfiles"]:
        resource["resource"]["attributes"] = [
            {"key": key, "value": {"stringValue": value}}
            for key, value in (("service.name", "kubelet"), ("k8s.node.name", node),
                               ("k8s.cluster.name", "aether-k8s"))
        ]
        for scope in resource["scopeProfiles"]:
            for profile in scope["profiles"]:
                kind = profile["sampleType"]
                if (strings[kind.get("typeStrindex", 0)], strings[kind.get("unitStrindex", 0)]) != ("cpu", "nanoseconds"):
                    continue
                for sample in profile["samples"]:
                    ns = sum(map(int, sample["values"]))
                    total += ns
                    # Protobuf JSON elides zero indices, including the first stack.
                    stack = d["stackTable"][sample.get("stackIndex", 0)]
                    names = set()
                    for i in stack.get("locationIndices", []):
                        for line in d["locationTable"][i].get("lines", []):
                            function = d["functionTable"][line.get("functionIndex", 0)]
                            names.add(strings[function.get("nameStrindex", 0)])
                    for name in names:
                        cumulative[name] += ns
    if not total or not cumulative:
        raise RuntimeError("No symbolized kubelet CPU profile found")
    print(f"{node} kubelet  {total / 1e9:.2f} CPU seconds  (inclusive shares overlap)")
    for name, ns in sorted(cumulative.items(), key=lambda item: (-item[1], item[0]))[:15]:
        print(f"{ns / total:6.1%}  {name}")


def validate_otlp_profile(data):
    """Reject OTLP profile payloads incompatible with Collector Contrib 0.167+."""
    dictionary = data.get("dictionary")
    if not isinstance(dictionary, dict):
        raise ValueError("OTLP profile payload missing dictionary")
    if not dictionary.get("stringTable"):
        raise ValueError("OTLP profile dictionary missing stringTable")
    if not dictionary.get("mappingTable"):
        raise ValueError(
            "OTLP profile dictionary missing mappingTable (re-convert raw .pprof with 0.167.0)"
        )
    if not data.get("resourceProfiles"):
        raise ValueError("OTLP profile payload missing resourceProfiles")


def publish(path, host):
    payload = path.read_bytes()
    validate_otlp_profile(json.loads(payload))
    env = os.environ.copy()
    if not env.get("SSH_AUTH_SOCK"):
        env["SSH_AUTH_SOCK"] = str(Path.home() / ".aether-toolbox/ssh/agent.sock")
    with path.open("rb") as profile:
        response = subprocess.check_output([
            "ssh", "-T", "-o", "ConnectTimeout=10", f"{host['admin']}@{host['ip']}",
            "curl -fsS --max-time 30 -H 'Content-Type: application/json' "
            "--data-binary @- http://127.0.0.1:14318/v1development/profiles",
        ], stdin=profile, env=env)
    partial = json.loads(response).get("partialSuccess", {})
    if int(partial.get("rejectedProfiles", 0)) or partial.get("errorMessage"):
        raise RuntimeError(f"Receiver rejected profiles: {response!r}")
    print("Published to monitoring-stack (otel_private.otel_profiles)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("node", help="Talos node named by the Grafana alert")
    parser.add_argument("--publish", action="store_true", help="also send the capture to monitoring-stack")
    args = parser.parse_args()
    vm = json.loads(subprocess.check_output(["yq", "-o=json", ".", "config/vm.yml"]))
    if args.node not in {v["name"] for k, v in vm.items() if k.startswith("talos_") and "name" in v}:
        parser.error("node must be a declared Talos node")
    context = subprocess.check_output(["kubectl", "config", "current-context"], text=True).strip()
    if context != CONTEXT or any(not Path(p).resolve().is_relative_to(ROOT)
                                 for p in os.environ.get("KUBECONFIG", "").split(os.pathsep) if p):
        parser.error(f"expected {CONTEXT} and repo or default kubeconfig")
    os.umask(0o077)
    directory = Path.home() / ".aether-toolbox/profiles"
    directory.mkdir(parents=True, exist_ok=True)
    print(f"Sampling {args.node} kubelet CPU for 60 seconds...", flush=True)
    raw = subprocess.check_output([
        "kubectl", "--context", CONTEXT, "--request-timeout=85s", "get", "--raw",
        f"/api/v1/nodes/{args.node}/proxy/debug/pprof/profile?seconds=60",
    ])
    data = convert(raw, directory)
    validate_otlp_profile(data)
    summarize(data, args.node)
    with tempfile.NamedTemporaryFile(dir=directory, prefix=f"{args.node}-", suffix=".json",
                                     mode="w", delete=False) as profile:
        json.dump(data, profile, separators=(",", ":"))
    raw_path = Path(profile.name).with_suffix(".pprof")
    raw_path.write_bytes(raw)
    print(f"Raw pprof saved in {raw_path}", flush=True)
    print(f"Local OTLP profile saved in {profile.name}", flush=True)
    if args.publish:
        publish(Path(profile.name), vm["monitoring_stack"])


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError, ValueError) as error:
        sys.exit(str(error))
