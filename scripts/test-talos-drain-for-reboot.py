#!/usr/bin/env python3
"""Offline test for `task talos:drain-for-reboot`.

Runs the real task target (and the script, for exit codes) with stub `kubectl`,
`talosctl`, `ssh`, `qm`, `shutdown` and `reboot` on PATH and a temporary state
directory. The stubs serve a scripted cluster that changes when it is cordoned,
when cnpg-system pods are deleted and when it is drained. Every call is
recorded. Never reaches a real cluster or host.

The etcd table layouts follow the Talos v1.14.2 source of `talosctl etcd`.
"""

from __future__ import annotations

import copy
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "scripts" / "talos-drain-for-reboot.sh"
NODE = "talos-niobe"
# Long enough for several reads on a slow runner.
POLLING = "15"
TOKEN = "SECRET-SERVICE-ACCOUNT-TOKEN"
IPS = {"talos-neo": "10.9.0.1", "talos-smith": "10.9.0.2", NODE: "10.9.0.3", "talos-trinity": "10.9.0.4"}
CONTROL_PLANE = ["talos-neo", "talos-smith", NODE]
MEMBERS = {"talos-neo": "1111111111111111", "talos-smith": "2222222222222222", NODE: "3333333333333333"}

STUB = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

root = Path(os.environ["STUB_DIR"])
tool, args = Path(sys.argv[0]).name, sys.argv[1:]
with (root / "calls.jsonl").open("a") as log:
    log.write(json.dumps([tool, *args]) + "\n")
if tool not in ("kubectl", "talosctl"):
    sys.exit(99)
world = json.loads((root / "world.json").read_text())
progress_path = root / "progress.json"
progress = json.loads(progress_path.read_text()) if progress_path.exists() else {"stage": "initial", "reads": {}}
stage = progress["stage"]


def save():
    progress_path.write_text(json.dumps(progress))


def advance(name):
    if name in world["fail"]:
        print(f"error: {name} failed", file=sys.stderr)
        sys.exit(1)
    progress["stage"] = {"cordon": "cordoned", "delete": "moved", "drain": "drained"}[name]
    save()


def listing(items):
    print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items, "metadata": {"resourceVersion": ""}}))


if tool == "talosctl":
    name = " ".join(a for a in args[2:])
    etcd = world["etcd"].get(stage, world["etcd"]["initial"])
    if args[0] != "-n" or name not in etcd:
        sys.exit(99)
    if etcd[name] is None:
        print("error: rpc unavailable", file=sys.stderr)
        sys.exit(1)
    sys.stdout.write(etcd[name])
    sys.exit(0)

while args and (args[0] == "--context" or args[0].startswith("--request-timeout")):
    args = args[2:] if args[0] == "--context" else args[1:]
if args == ["config", "current-context"]:
    print(world["context"])
elif args[:2] == ["get", "nodes"]:
    listing(world["nodes"])
elif args[0] == "get" and args[1].startswith("pods,"):
    reads = progress["reads"].get(stage, 0)
    progress["reads"][stage] = reads + 1
    save()
    snapshots = world["snapshots"][stage]
    snapshot = snapshots[min(reads, len(snapshots) - 1)]
    if isinstance(snapshot, str):
        sys.stdout.write(snapshot)
    else:
        listing(snapshot)
elif args[0] == "get" and args[1].startswith("volumeattachments"):
    listing(world["attachments"].get(stage, []))
elif args[0] in ("cordon", "drain"):
    advance(args[0])
elif args[:2] == ["delete", "pod"]:
    advance("delete")
else:
    sys.exit(99)
'''


# --- object fixtures ---------------------------------------------------------

def owner(api: str, kind: str, name: str, controller: bool = True) -> dict:
    return {"apiVersion": api, "kind": kind, "name": name, "uid": f"uid-{name}",
            "controller": controller, "blockOwnerDeletion": True}


def pod(ns: str, name: str, node: str | None, ref: dict | None = None, *, phase: str = "Running",
        ready: bool = True, labels: dict | None = None, annotations: dict | None = None) -> dict:
    meta = {"name": name, "namespace": ns, "uid": f"uid-{name}", "labels": labels or {},
            "annotations": annotations or {}, "creationTimestamp": "2026-12-01T00:00:00Z"}
    if ref:
        meta["ownerReferences"] = [ref]
    status = {"phase": phase, "conditions": [
        {"type": "PodScheduled", "status": "True"},
        {"type": "Ready", "status": "True" if ready else "False"},
    ]}
    spec = {"containers": [{"name": "app", "image": "example"}]}
    if node:
        spec["nodeName"] = node
    return {"apiVersion": "v1", "kind": "Pod", "metadata": meta, "spec": spec, "status": status}


def unschedulable(p: dict) -> dict:
    p["spec"].pop("nodeName", None)
    p["status"] = {"phase": "Pending", "conditions": [
        {"type": "PodScheduled", "status": "False", "reason": "Unschedulable"}]}
    return p


def terminating(p: dict) -> dict:
    p["metadata"]["deletionTimestamp"] = "2026-12-22T10:00:00Z"
    return p


def controller_object(api: str, kind: str, ns: str, name: str, replicas: int, ref: dict | None = None) -> dict:
    """Deployment, ReplicaSet, StatefulSet or CNPG Cluster. Status always claims all ready."""
    meta = {"name": name, "namespace": ns, "uid": f"uid-{name}", "generation": 1}
    if ref:
        meta["ownerReferences"] = [ref]
    field = "instances" if kind == "Cluster" else "replicas"
    return {"apiVersion": api, "kind": kind, "metadata": meta, "spec": {field: replicas},
            "status": {field: replicas, "readyReplicas": replicas, "readyInstances": replicas,
                       "availableReplicas": replicas}}


def deployment(ns: str, name: str, replicas: int = 1) -> list[dict]:
    return [controller_object("apps/v1", "Deployment", ns, name, replicas),
            controller_object("apps/v1", "ReplicaSet", ns, f"{name}-abc12", replicas,
                              owner("apps/v1", "Deployment", name))]


def deployment_pod(ns: str, name: str, suffix: str, node: str | None, **kw) -> dict:
    return pod(ns, f"{name}-abc12-{suffix}", node, owner("apps/v1", "ReplicaSet", f"{name}-abc12"), **kw)


def virtual_pod(name: str, node: str | None, kind: str, virtual_owner: str, *, api: str | None = None,
                template_hash: str | None = None, controller: bool = True, **kw) -> dict:
    api = api or ("postgresql.cnpg.io/v1" if kind == "Cluster" else "apps/v1")
    labels = {"vcluster.loft.sh/managed-by": "seven30", "vcluster.loft.sh/namespace": "shop"}
    if template_hash:
        labels["pod-template-hash"] = template_hash
    annotations = {
        "vcluster.loft.sh/namespace": "shop",
        "vcluster.loft.sh/owner-references": json.dumps([owner(api, kind, virtual_owner)]),
        "vcluster.loft.sh/token-abcdef": TOKEN,
    }
    return pod("vc-seven30", f"{name}-x-shop-x-seven30", node,
               owner("v1", "Service", "seven30", controller), labels=labels, annotations=annotations, **kw)


def node_object(name: str) -> dict:
    labels = {"kubernetes.io/hostname": name}
    if name in CONTROL_PLANE:
        labels["node-role.kubernetes.io/control-plane"] = ""
    return {"apiVersion": "v1", "kind": "Node", "metadata": {"name": name, "labels": labels}, "spec": {},
            "status": {"addresses": [{"type": "InternalIP", "address": IPS[name]},
                                     {"type": "Hostname", "address": name}],
                       "conditions": [{"type": "Ready", "status": "True"}]}}


def attachment(node: str) -> dict:
    return {"apiVersion": "storage.k8s.io/v1", "kind": "VolumeAttachment",
            "metadata": {"name": "csi-0123"},
            "spec": {"attacher": "rbd.csi.ceph.com", "nodeName": node,
                     "source": {"persistentVolumeName": "pvc-1"}},
            "status": {"attached": True}}


OBJECTS = [
    *deployment("cnpg-system", "cnpg-operator"),
    *deployment("coder", "coder"),
    controller_object("apps/v1", "StatefulSet", "vc-seven30", "seven30", 1),
    controller_object("postgresql.cnpg.io/v1", "Cluster", "immich", "immich-db", 2),
]


def pods_on_niobe() -> list[dict]:
    """The pods before the drain."""
    return [
        pod("kube-system", "cilium-x1", NODE, owner("apps/v1", "DaemonSet", "cilium")),
        pod("kube-system", f"kube-apiserver-{NODE}", NODE, owner("v1", "Node", NODE),
            annotations={"kubernetes.io/config.mirror": "abc"}),
        pod("batch", "done-job-1", NODE, owner("batch/v1", "Job", "done-job"), phase="Succeeded", ready=False),
        deployment_pod("cnpg-system", "cnpg-operator", "old", NODE),
        deployment_pod("coder", "coder", "old", NODE),
        pod("vc-seven30", "seven30-0", NODE, owner("apps/v1", "StatefulSet", "seven30")),
        pod("immich", "immich-db-1", "talos-neo", owner("postgresql.cnpg.io/v1", "Cluster", "immich-db")),
        pod("immich", "immich-db-2", NODE, owner("postgresql.cnpg.io/v1", "Cluster", "immich-db")),
        virtual_pod("web-7f9c-aaaaa", NODE, "ReplicaSet", "web-7f9c", template_hash="7f9c"),
        virtual_pod("web-7f9c-bbbbb", "talos-smith", "ReplicaSet", "web-7f9c", template_hash="7f9c"),
        virtual_pod("shopdb-1", NODE, "Cluster", "shopdb"),
    ]


def moved_cnpg(pods: list[dict]) -> list[dict]:
    kept = [p for p in pods if p["metadata"]["name"] != "cnpg-operator-abc12-old"]
    return [*kept, deployment_pod("cnpg-system", "cnpg-operator", "new", "talos-neo")]


def pods_after_drain() -> list[dict]:
    """Replacements on other nodes; the vcluster web pod has a new ReplicaSet hash."""
    stay = [p for p in pods_on_niobe()
            if p["metadata"]["name"] in ("cilium-x1", f"kube-apiserver-{NODE}", "done-job-1")]
    return [
        *stay,
        deployment_pod("cnpg-system", "cnpg-operator", "new", "talos-neo"),
        deployment_pod("coder", "coder", "new", "talos-neo"),
        pod("vc-seven30", "seven30-0", "talos-smith", owner("apps/v1", "StatefulSet", "seven30")),
        pod("immich", "immich-db-1", "talos-neo", owner("postgresql.cnpg.io/v1", "Cluster", "immich-db")),
        pod("immich", "immich-db-2", "talos-smith", owner("postgresql.cnpg.io/v1", "Cluster", "immich-db")),
        virtual_pod("web-5d5d-ccccc", "talos-neo", "ReplicaSet", "web-5d5d", template_hash="5d5d"),
        virtual_pod("web-7f9c-bbbbb", "talos-smith", "ReplicaSet", "web-7f9c", template_hash="7f9c"),
        virtual_pod("shopdb-1", "talos-neo", "Cluster", "shopdb"),
    ]


def table(rows: list[list[str]]) -> str:
    """Go tabwriter with padding 3, as talosctl prints it."""
    widths = [max(len(row[i]) for row in rows) + 3 for i in range(len(rows[0]))]
    return "".join("".join(cell.ljust(w) for cell, w in zip(row[:-1], widths)) + row[-1] + "\n" for row in rows)


def etcd_output(*, learner: str = "false", errors: str = "", members: int = 3, alarm: str = "") -> dict:
    names = CONTROL_PLANE[:members]
    member_rows = [["NODE", "ID", "HOSTNAME", "PEER URLS", "CLIENT URLS", "LEARNER"]] + [
        [IPS["talos-neo"], MEMBERS[n], n, f"https://{IPS[n]}:2380", f"https://{IPS[n]}:2379", learner] for n in names]
    status_rows = [["NODE", "MEMBER", "DB SIZE", "IN USE", "LEADER", "RAFT INDEX", "RAFT TERM",
                    "RAFT APPLIED INDEX", "LEARNER", "PROTOCOL", "STORAGE", "ERRORS"]] + [
        [IPS[n], MEMBERS[n], "412 MB", "211 MB (51.21%)", MEMBERS["talos-neo"], "900", "7", "900",
         "false", "3.6.4", "3.6.0", errors if n == NODE else ""] for n in names]
    return {"etcd members": table(member_rows), "etcd status": table(status_rows), "etcd alarm list": alarm}


def happy_world() -> dict:
    before = [*OBJECTS, *pods_on_niobe()]
    return {
        "context": "admin@aether-k8s",
        "nodes": [node_object(n) for n in IPS],
        "snapshots": {
            "initial": [before],
            "cordoned": [copy.deepcopy(before)],
            "moved": [[*OBJECTS, *moved_cnpg(pods_on_niobe())]],
            "drained": [[*OBJECTS, *pods_after_drain()]],
        },
        "attachments": {"initial": [attachment(NODE)], "drained": [attachment("talos-neo")]},
        "etcd": {"initial": etcd_output()},
        "fail": [],
    }


def named(items: list, name: str) -> dict:
    return next(i for i in items if i["metadata"]["name"] == name)


def without(items: list, *names: str) -> list:
    return [i for i in items if i["metadata"]["name"] not in names]


# --- runner ------------------------------------------------------------------

class Run:
    def __init__(self, tmp: Path, result: subprocess.CompletedProcess):
        self.code = result.returncode
        self.out = result.stdout + result.stderr
        log = tmp / "calls.jsonl"
        self.calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        self.state_file = tmp / "cache" / "drain" / f"{NODE}.json"

    def mutations(self) -> list[str]:
        found = []
        for tool, *args in self.calls:
            if tool == "kubectl":
                found += [a for a in args if a in ("cordon", "delete", "drain", "uncordon", "patch", "apply")]
        return found

    def snapshots(self, after: str) -> int:
        start = next(i for i, call in enumerate(self.calls) if after in call)
        return sum(any(a.startswith("pods,") for a in call) for call in self.calls[start:])


def check(case: str, condition: bool, run: Run) -> None:
    if not condition:
        calls = "\n".join(" ".join(c) for c in run.calls)
        print(f"FAIL: [{case}] exit={run.code}\n{run.out}\ncalls:\n{calls}", file=sys.stderr)
        raise SystemExit(1)


def invoke(tmp: Path, world: dict, *, args: tuple[str, ...] = (NODE,), direct: bool = True, wait: str = "0") -> Run:
    bin_dir = tmp / "bin"
    if not bin_dir.exists():
        bin_dir.mkdir()
        for tool in ("kubectl", "talosctl", "ssh", "qm", "shutdown", "reboot"):
            (bin_dir / tool).write_text(STUB)
            (bin_dir / tool).chmod(0o755)
    for stale in ("calls.jsonl", "progress.json"):
        (tmp / stale).unlink(missing_ok=True)
    (tmp / "world.json").write_text(json.dumps(world))
    env = os.environ | {
        "PATH": f"{bin_dir}:{os.environ['PATH']}", "STUB_DIR": str(tmp), "HOME": str(tmp),
        "AETHER_CACHE_DIR": str(tmp / "cache"),
        "AETHER_DRAIN_WAIT_SECONDS": wait, "AETHER_DRAIN_POLL_SECONDS": "1",
    }
    command = ["bash", str(SCRIPT), *args] if direct else ["task", "talos:drain-for-reboot", "--", *args]
    result = subprocess.run(command, cwd=REPO, env=env, capture_output=True, text=True, timeout=120)
    run = Run(tmp, result)

    for tool, *call in run.calls:
        check("forbidden call", tool in ("kubectl", "talosctl"), run)
        check("forbidden verb", not {"shutdown", "reboot", "reset", "uncordon", "--force"} & set(call), run)
        if tool == "talosctl":
            check("talosctl is read-only", call[2:] in (["etcd", "members"], ["etcd", "status"],
                                                        ["etcd", "alarm", "list"]), run)
        elif call[:2] != ["config", "current-context"]:
            check("host context pinned", call[:2] == ["--context", "admin@aether-k8s"], run)
    stored = "".join(p.read_text() for p in (tmp / "cache").rglob("*") if p.is_file())
    check("no token in output or state", TOKEN not in run.out + stored, run)
    return run


def scenario(case: str, world: dict, mutations: list[str], *expected: str, wait: str = "0") -> Run:
    """A failing run: exit 1, exactly these mutations, and these messages."""
    with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
        run = invoke(Path(name), world, wait=wait)
        check(case, run.code == 1, run)
        check(case, run.mutations() == mutations, run)
        check(case, "DO NOT REBOOT" in run.out and "ready for the owner" not in run.out, run)
        hint = f"kubectl --context admin@aether-k8s uncordon {NODE}"
        check(case, (hint in run.out) == bool(mutations), run)
        for text in expected:
            check(f"{case}: expected {text!r}", text in run.out, run)
        check(case, run.state_file.exists() or len(mutations) < 2, run)
        return run


# --- cases -------------------------------------------------------------------

def full_pass() -> None:
    with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
        run = invoke(Path(name), happy_world(), direct=False)
        check("full pass", run.code == 0, run)
        check("mutation order", run.mutations() == ["cordon", "delete", "drain"], run)
        kubectl = [call[1:] for call in run.calls if call[0] == "kubectl"]
        delete = next(c for c in kubectl if "delete" in c)
        check("deletes only the cnpg-system pod", delete[-5:] == [
            "pod", "--namespace", "cnpg-system", "--wait=false", "cnpg-operator-abc12-old"], run)
        drain = next(c for c in kubectl if "drain" in c)
        check("drain flags", drain[2:] == ["drain", NODE, "--ignore-daemonsets", "--delete-emptydir-data",
                                           "--disable-eviction", "--timeout=10m"], run)
        check("report", all(t in run.out for t in ("ready for the owner to shut down", "Drain started",
                                                   "ended", "duration")), run)
        check("state removed", not run.state_file.exists(), run)


def usage_errors() -> None:
    wrong_context = happy_world() | {"context": "admin@other"}
    cases = [
        ("no node", happy_world(), (), "0"),
        ("two nodes", happy_world(), (NODE, "talos-neo"), "0"),
        ("flag as node", happy_world(), ("--force",), "0"),
        ("wait above 10 minutes", happy_world(), (NODE,), "601"),
        ("unknown node", happy_world(), ("talos-ghost",), "0"),
        ("wrong context", wrong_context, (NODE,), "0"),
    ]
    for case, world, args, wait in cases:
        with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
            run = invoke(Path(name), world, args=args, wait=wait)
            check(case, run.code == 2 and run.mutations() == [], run)
            if case not in ("unknown node", "wrong context"):
                check(f"{case}: no cluster call", run.calls == [], run)
    with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
        run = invoke(Path(name), happy_world(), args=(), direct=False)
        check("task without node", run.code != 0 and run.calls == [], run)


def preflight_failures() -> None:
    def case(name: str, change, *expected: str) -> None:
        world = happy_world()
        change(world)
        scenario(name, world, [], "step 1 preflight", *expected)

    def snapshot(world: dict) -> list:
        return world["snapshots"]["initial"][0]

    def etcd(**kw):
        return lambda w: w["etcd"].update(initial=etcd_output(**kw))

    def etcd_raw(command: str, output: str | None):
        return lambda w: w["etcd"]["initial"].update({command: output})

    case("two control planes", lambda w: w["nodes"].pop(0), "expected 3 control-plane nodes, found 2")
    case("control plane not ready",
         lambda w: named(w["nodes"], "talos-neo")["status"]["conditions"][0].update(status="Unknown"),
         "Node talos-neo is not Ready")
    case("two etcd members", etcd(members=2), "etcd")
    case("etcd learner", etcd(learner="true"), "etcd")
    case("etcd member error", etcd(errors="etcdserver: no leader"), "etcd")
    case("etcd alarm", etcd(alarm=table([["NODE", "MEMBER", "ALARM"], [IPS[NODE], MEMBERS[NODE], "NOSPACE"]])),
         "NOSPACE")
    case("malformed etcd members", etcd_raw("etcd members", "something unexpected\n"), "etcd")
    case("empty etcd status", etcd_raw("etcd status", ""), "etcd")
    case("talosctl fails", etcd_raw("etcd alarm list", None), "etcd alarm list failed")
    case("unparsable kubectl output", lambda w: w["snapshots"].update(initial=["not json"]), "cannot read pods")
    case("empty kubectl output", lambda w: w["snapshots"].update(initial=[""]), "cannot read pods")
    case("cnpg-system not ready",
         lambda w: named(snapshot(w), "cnpg-operator-abc12-old")["status"]["conditions"][1].update(status="False"),
         "Deployment cnpg-system/cnpg-operator: 0 of 1")
    case("no cnpg-system deployment",
         lambda w: w["snapshots"].update(initial=[without(snapshot(w), "cnpg-operator")]), "cnpg-system")
    case("database not ready",
         lambda w: named(snapshot(w), "immich-db-1")["status"]["conditions"][1].update(status="False"),
         "Cluster immich/immich-db: 1 of 2")

    def short_replica(w):
        w["snapshots"]["initial"] = [[*without(snapshot(w), "coder"),
                                      controller_object("apps/v1", "Deployment", "coder", "coder", 2),
                                      unschedulable(deployment_pod("coder", "coder", "wait", None))]]
    case("preflight allows no missing replica", short_replica, "Deployment coder/coder: 1 of 2")


def blocking_pods() -> None:
    cases = {
        "no controller": (pod("tools", "shell", NODE), "Pod tools/shell: no controller"),
        "service owner without controller flag": (
            virtual_pod("loose", NODE, "ReplicaSet", "loose-1", template_hash="1", controller=False),
            "loose-x-shop-x-seven30: no controller"),
        "unknown kind": (pod("sb", "box", NODE, owner("agents.x-k8s.io/v1", "Sandbox", "box")),
                         "Pod sb/box: controller Sandbox"),
        "deskplane session": (pod("deskplane", "s1", NODE, owner("deskplane.dev/v1", "DeskplaneSession", "s1")),
                              "controller DeskplaneSession"),
        "running job": (pod("batch", "job-1", NODE, owner("batch/v1", "Job", "job")), "Pod batch/job-1: controller Job"),
        "bare replicaset": (pod("tools", "rs-1", NODE, owner("apps/v1", "ReplicaSet", "orphan")),
                            "Pod tools/rs-1: controller ReplicaSet"),
        "virtual daemonset": (virtual_pod("agent", NODE, "DaemonSet", "agent"), "agent-x-shop-x-seven30"),
        "virtual job": (virtual_pod("migrate", NODE, "Job", "migrate", api="batch/v1"), "migrate-x-shop-x-seven30"),
    }
    broken = virtual_pod("broken", NODE, "StatefulSet", "broken")
    broken["metadata"]["annotations"]["vcluster.loft.sh/owner-references"] = f"{{{TOKEN}"
    cases["unparsable vcluster annotation"] = (broken, "broken-x-shop-x-seven30")
    missing = virtual_pod("bare", NODE, "StatefulSet", "bare")
    del missing["metadata"]["annotations"]["vcluster.loft.sh/owner-references"]
    cases["missing vcluster annotation"] = (missing, "bare-x-shop-x-seven30")

    for case, (extra, message) in cases.items():
        world = happy_world()
        for stage in ("initial", "cordoned"):
            world["snapshots"][stage][0].append(extra)
        scenario(case, world, ["cordon"], "step 4 blocking pods", message)


def command_and_move_failures() -> None:
    scenario("cordon fails", happy_world() | {"fail": ["cordon"]}, ["cordon"], "step 2 cordon")

    world = happy_world()
    late = deployment_pod("late", "late", "x", NODE, ready=False)
    world["snapshots"]["cordoned"][0].extend([*deployment("late", "late"), late])
    scenario("newly seen workload not ready", world, ["cordon"], "step 3 record", "Deployment late/late: 0 of 1")

    scenario("delete fails", happy_world() | {"fail": ["delete"]}, ["cordon", "delete"], "step 5 move cnpg-system")

    world = happy_world()
    named(world["snapshots"]["moved"][0], "cnpg-operator-abc12-new")["status"]["conditions"][1]["status"] = "False"
    run = scenario("cnpg-system not ready elsewhere", world, ["cordon", "delete"],
                   "step 5 move cnpg-system", "Deployment cnpg-system/cnpg-operator: 0 of 1", wait=POLLING)
    check("waits for cnpg-system", run.snapshots(after="delete") > 1, run)

    scenario("drain fails", happy_world() | {"fail": ["drain"]}, ["cordon", "delete", "drain"], "step 6 drain")

    world = happy_world()
    for stage in ("initial", "cordoned"):
        world["snapshots"][stage] = [[*OBJECTS, *moved_cnpg(pods_on_niobe())]]
    with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
        run = invoke(Path(name), world)
        check("no cnpg-system pod on node", run.code == 0 and run.mutations() == ["cordon", "drain"], run)


def verify_world(change) -> dict:
    world = happy_world()
    pods = pods_after_drain()
    change(pods)
    world["snapshots"]["drained"] = [[*OBJECTS, *pods]]
    return world


def verify_failures() -> None:
    all_mutations = ["cordon", "delete", "drain"]

    def case(name: str, change, *expected: str) -> Run:
        return scenario(name, verify_world(change), all_mutations, "step 7 verify", *expected)

    def replace(pods: list, name: str, new: dict | None) -> None:
        pods.remove(named(pods, name))
        if new:
            pods.append(new)

    # The Cluster status still reports 2 of 2 ready instances.
    world = verify_world(lambda pods: replace(pods, "immich-db-2", None))
    run = scenario("cluster status is not proof", world, all_mutations,
                   "Cluster immich/immich-db: 1 of 2 Ready pods on other nodes", wait=POLLING)
    check("waits before failing", run.snapshots(after="drain") > 1, run)

    case("vcluster database stays Pending",
         lambda p: replace(p, "shopdb-1-x-shop-x-seven30",
                           virtual_pod("shopdb-1", None, "Cluster", "shopdb", phase="Pending", ready=False)),
         "virtual Cluster shop/shopdb", "0 of 1")
    case("terminating replacement does not count",
         lambda p: terminating(named(p, "coder-abc12-new")),
         "Deployment coder/coder: 0 of 1")
    case("replacement on the drained node does not count",
         lambda p: named(p, "coder-abc12-new")["spec"].update(nodeName=NODE),
         "Deployment coder/coder: 0 of 1", "Pod coder/coder-abc12-new is still on the node")
    case("leftover pod", lambda p: p.append(pod("tools", "shell", NODE)), "Pod tools/shell is still on the node")
    case("unschedulable cluster needs full count",
         lambda p: unschedulable(named(p, "immich-db-2")), "Cluster immich/immich-db: 1 of 2")
    case("zero ready is not excused",
         lambda p: unschedulable(named(p, "coder-abc12-new")), "Deployment coder/coder: 0 of 1")

    world = happy_world()
    world["attachments"]["drained"] = [attachment(NODE)]
    scenario("volume still attached", world, all_mutations, "VolumeAttachment csi-0123 still names the node")

    world = happy_world()
    world["etcd"]["drained"] = etcd_output(members=2)
    scenario("etcd degraded after drain", world, all_mutations, "step 7 verify", "etcd")


def verify_passes() -> None:
    def passes(case: str, world: dict, wait: str = "0") -> Run:
        with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
            run = invoke(Path(name), world, wait=wait)
            check(case, run.code == 0, run)
            return run

    # One virtual web replica is Ready, the other cannot be scheduled.
    def pend(pods: list) -> None:
        unschedulable(named(pods, "web-5d5d-ccccc-x-shop-x-seven30"))
    passes("unschedulable replica is allowed", verify_world(pend))

    world = happy_world()
    ready = world["snapshots"]["drained"][0]
    world["snapshots"]["drained"] = [without(ready, "coder-abc12-new"), without(ready, "coder-abc12-new"), ready]
    run = passes("replacement becomes Ready while waiting", world, wait="30")
    check("re-reads until Ready", run.snapshots(after="drain") == 3, run)


def rerun_after_partial_drain() -> None:
    with tempfile.TemporaryDirectory(prefix="talos-drain-test-") as name:
        tmp = Path(name)
        first = invoke(tmp, happy_world() | {"fail": ["drain"]})
        check("first run", first.code == 1 and first.state_file.exists(), first)

        # The first drain removed coder and one web replica; neither came back.
        world = happy_world()
        gone = ("coder-abc12-old", "web-7f9c-aaaaa-x-shop-x-seven30")
        for stage in ("initial", "cordoned", "moved"):
            world["snapshots"][stage] = [without(world["snapshots"]["moved"][0], *gone)]
        world["snapshots"]["drained"] = [without(world["snapshots"]["drained"][0],
                                                 "coder-abc12-new", "web-5d5d-ccccc-x-shop-x-seven30")]
        second = invoke(tmp, world)
        check("rerun still checks moved workloads", second.code == 1 and all(t in second.out for t in (
            "Deployment coder/coder: 0 of 1", "virtual ReplicaSet shop/web", "1 of 2")), second)
        check("state kept", second.state_file.exists(), second)

        third = invoke(tmp, happy_world())
        check("passes once recovered", third.code == 0 and not third.state_file.exists(), third)

        third.state_file.write_text("{broken")
        corrupt = invoke(tmp, happy_world())
        check("corrupt state file", corrupt.code == 1 and corrupt.mutations() == [], corrupt)


def main() -> None:
    cases = (full_pass, usage_errors, preflight_failures, blocking_pods, command_and_move_failures,
             verify_failures, verify_passes, rerun_after_partial_drain)
    # Each case has its own temporary directory, so they can run side by side.
    with ThreadPoolExecutor() as pool:
        for case, done in [(case, pool.submit(case)) for case in cases]:
            done.result()
            print(f"ok: {case.__name__}")


if __name__ == "__main__":
    main()
