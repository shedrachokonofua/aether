#!/usr/bin/env python3
"""Offline unit tests for scripts/otel-fleet-census.py."""

from __future__ import annotations

import datetime as dt
import importlib.util
from pathlib import Path
import unittest

SCRIPT_PATH = Path(__file__).resolve().parent / "otel-fleet-census.py"
SPEC = importlib.util.spec_from_file_location("otel_fleet_census", SCRIPT_PATH)
assert SPEC and SPEC.loader
census = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(census)


def make_pod(
    uid: str,
    namespace: str,
    name: str,
    *,
    phase: str = "Running",
    node: str = "talos-trinity",
    runtime_class: str | None = None,
    owner_refs: list[dict] | None = None,
    annotations: dict | None = None,
    containers: list[dict] | None = None,
    init_containers: list[dict] | None = None,
) -> dict:
    spec: dict = {"nodeName": node}
    if runtime_class:
        spec["runtimeClassName"] = runtime_class
    meta: dict = {
        "uid": uid,
        "namespace": namespace,
        "name": name,
        "annotations": annotations or {},
        "labels": {},
    }
    if owner_refs is not None:
        meta["ownerReferences"] = owner_refs
    status: dict = {
        "phase": phase,
        "startTime": "2026-12-13T04:00:00Z",
        "containerStatuses": containers or [],
        "initContainerStatuses": init_containers or [],
    }
    return {"metadata": meta, "spec": spec, "status": status}


class StripPrefixTests(unittest.TestCase):
    def test_strip_runtime_prefixes(self) -> None:
        self.assertEqual(
            census.strip_runtime_prefix("containerd://abcdef123456"), "abcdef123456"
        )
        self.assertEqual(
            census.strip_runtime_prefix("cri-o://99887766"), "99887766"
        )
        self.assertEqual(
            census.strip_runtime_prefix("docker://deadbeef"), "deadbeef"
        )
        self.assertEqual(census.strip_runtime_prefix("barecid"), "barecid")
        self.assertEqual(census.strip_runtime_prefix(""), "")


class TimestampParsingTests(unittest.TestCase):
    def test_parse_end_utc_formats(self) -> None:
        self.assertEqual(
            census.parse_end_utc("2026-12-13 05:21:00"),
            dt.datetime(2026, 12, 13, 5, 21, 0, tzinfo=dt.timezone.utc),
        )
        self.assertEqual(
            census.parse_end_utc("2026-12-13T05:21:00Z"),
            dt.datetime(2026, 12, 13, 5, 21, 0, tzinfo=dt.timezone.utc),
        )
        self.assertEqual(
            census.parse_end_utc("2026-12-13T00:21:00-05:00"),
            dt.datetime(2026, 12, 13, 5, 21, 0, tzinfo=dt.timezone.utc),
        )
        with self.assertRaises(ValueError):
            census.parse_end_utc("not-a-timestamp")


class OwnerResolutionTests(unittest.TestCase):
    def test_deployment_from_replicaset(self) -> None:
        pod = make_pod(
            "u1",
            "siren",
            "lute-7f9b8c6d5-abcde",
            owner_refs=[{"kind": "ReplicaSet", "name": "lute-7f9b8c6d5"}],
        )
        self.assertEqual(census.resolve_owner(pod), ("Deployment", "lute"))

    def test_cronjob_from_job(self) -> None:
        pod = make_pod(
            "u2",
            "siren",
            "lute-backup-28901234-xyz",
            owner_refs=[{"kind": "Job", "name": "lute-backup-28901234"}],
        )
        self.assertEqual(census.resolve_owner(pod), ("CronJob", "lute-backup"))

    def test_manual_job_stays_job(self) -> None:
        pod = make_pod(
            "u3",
            "siren",
            "oneoff-migrate-abc",
            owner_refs=[{"kind": "Job", "name": "oneoff-migrate"}],
        )
        self.assertEqual(census.resolve_owner(pod), ("Job", "oneoff-migrate"))

    def test_static_mirror_pod(self) -> None:
        pod = make_pod(
            "u4",
            "kube-system",
            "kube-apiserver-talos-neo",
            owner_refs=[{"kind": "Node", "name": "talos-neo"}],
            annotations={"kubernetes.io/config.mirror": "hash123"},
        )
        self.assertEqual(
            census.resolve_owner(pod), ("StaticPod", "kube-apiserver-talos-neo")
        )

    def test_cnpg_cluster_and_standalone_pod(self) -> None:
        cnpg = make_pod(
            "u5",
            "pop",
            "pop-1",
            owner_refs=[{"kind": "Cluster", "name": "pop"}],
        )
        self.assertEqual(census.resolve_owner(cnpg), ("Cluster", "pop"))
        bare = make_pod("u6", "personal-tasks", "task-01m9")
        self.assertEqual(census.resolve_owner(bare), ("Pod", "task-01m9"))


class EnumAndProducerTests(unittest.TestCase):
    def test_case_insensitive_span_kind(self) -> None:
        for raw, expected in (
            ("Server", "server"),
            ("SERVER", "server"),
            ("SPAN_KIND_SERVER", "server"),
            ("Client", "client"),
            ("SPAN_KIND_CLIENT", "client"),
            ("Internal", "internal"),
            ("Consumer", "consumer"),
            ("Producer", "producer"),
            ("", "unspecified"),
        ):
            self.assertEqual(census.normalize_span_kind(raw), expected)

    def test_case_insensitive_error_status(self) -> None:
        for raw in ("Error", "error", "ERROR", "STATUS_CODE_ERROR", "status_code_error"):
            self.assertTrue(census.is_error_status(raw))
        for raw in ("Ok", "Unset", "", "STATUS_CODE_OK"):
            self.assertFalse(census.is_error_status(raw))

    def test_traces_sql_uses_case_insensitive_error_check(self) -> None:
        sql = census.build_traces_sql("2026-12-13 04:00:00", "2026-12-13 05:00:00")
        self.assertIn("lower(StatusCode) IN ('error', 'status_code_error')", sql)

    def test_classify_span_producer(self) -> None:
        self.assertEqual(census.classify_span_producer("envoy.router", "istio-proxy"), "proxy")
        self.assertEqual(census.classify_span_producer("", "caddy"), "proxy")
        self.assertEqual(
            census.classify_span_producer("@opentelemetry/instrumentation-http", "orion"),
            "auto",
        )
        self.assertEqual(
            census.classify_span_producer("opentelemetry.instrumentation.fastapi", "svc"),
            "auto",
        )
        self.assertEqual(census.classify_span_producer("beyla.ebpf", "app"), "auto")
        self.assertEqual(census.classify_span_producer("coupe/core", "lute-core"), "app")
        self.assertEqual(census.classify_span_producer("pop", "pop-api"), "app")
        self.assertEqual(census.classify_span_producer("", "mystery-svc"), "unknown")

    def test_viewer_profile_sql_adapts_columns(self) -> None:
        sql = census.build_viewer_profile_sql(
            {"bucket", "pod_uid", "container_id", "node", "sample_count", "profile_rows", "trace_span_linked_rows"},
            "2026-12-13 04:00:00",
            "2026-12-13 04:45:00",
            "2026-12-13 05:00:00",
        )
        self.assertIn("FROM otel.profile_coverage_census_minute", sql)
        self.assertNotIn("otel_private", sql)
        self.assertIn("toUInt64(sum(sample_count)) AS samples_1h", sql)
        self.assertIn("toUInt64(sum(trace_span_linked_rows)) AS linked_rows_1h", sql)


class CensusComputationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.k8s_payload = {
            "items": [
                # Regular running app pod with full 4-signal direct join
                make_pod(
                    "uid-app-1",
                    "pop",
                    "pop-api-abcde-11111",
                    node="talos-trinity",
                    owner_refs=[{"kind": "ReplicaSet", "name": "pop-api-abcde"}],
                    containers=[
                        {
                            "name": "pop-api",
                            "state": {"running": {"startedAt": "2026-12-13T04:00:00Z"}},
                            "lastState": {
                                "terminated": {"containerID": "containerd://priorcid001"}
                            },
                            "containerID": "containerd://cid-app-1",
                            "image": "registry.gitlab.home.shdr.ch/so/pop:v1",
                            "imageID": "registry.gitlab.home.shdr.ch/so/pop@sha256:aaa111",
                        }
                    ],
                ),
                # Running pod with valid log TraceId+SpanId, but NO actual join in otel_traces
                make_pod(
                    "uid-app-2",
                    "siren",
                    "lute-12345-22222",
                    node="talos-neo",
                    owner_refs=[{"kind": "ReplicaSet", "name": "lute-12345"}],
                    containers=[
                        {
                            "name": "lute",
                            "state": {"running": {"startedAt": "2026-12-13T04:00:00Z"}},
                            "containerID": "containerd://cid-app-2",
                            "image": "registry.gitlab.home.shdr.ch/so/lute:v2",
                            "imageID": "registry.gitlab.home.shdr.ch/so/lute@sha256:bbb222",
                        }
                    ],
                ),
                # Running Kata guest pod (ineligible for host eBPF guest stacks)
                make_pod(
                    "uid-kata-1",
                    "personal-tasks",
                    "dev-sandbox-86vcm",
                    node="talos-smith",
                    runtime_class="kata-reclaim",
                    owner_refs=[{"kind": "Sandbox", "name": "dev-sandbox-86vcm"}],
                    containers=[
                        {
                            "name": "sandbox",
                            "state": {"running": {"startedAt": "2026-12-13T04:00:00Z"}},
                            "containerID": "containerd://cid-kata-guest-1",
                            "image": "sandbox:latest",
                            "imageID": "sandbox@sha256:ccc333",
                        }
                    ],
                ),
                # Running vCluster pod (vc-seven30)
                make_pod(
                    "uid-vc-1",
                    "vc-seven30",
                    "demo-api-6c756f9674-62dhs-x-default-x-seven30",
                    node="talos-dozer",
                    owner_refs=[{"kind": "Service", "name": "seven30"}],
                    containers=[
                        {
                            "name": "demo-api",
                            "state": {"running": {"startedAt": "2026-12-13T04:00:00Z"}},
                            "containerID": "containerd://cid-vc-1",
                            "image": "demo-api:v1",
                            "imageID": "demo-api@sha256:ddd444",
                        }
                    ],
                ),
                # Completed CronJob pod (must live in history_pods, NOT running_pods)
                make_pod(
                    "uid-hist-1",
                    "siren",
                    "lute-backup-28901234-done",
                    phase="Succeeded",
                    node="talos-trinity",
                    owner_refs=[{"kind": "Job", "name": "lute-backup-28901234"}],
                    containers=[
                        {
                            "name": "backup",
                            "state": {"terminated": {"exitCode": 0}},
                            "containerID": "containerd://cid-hist-1",
                            "image": "backup:v1",
                            "imageID": "backup@sha256:eee555",
                        }
                    ],
                ),
            ]
        }

    def test_denominators_joins_kata_and_vcluster(self) -> None:
        snap = census.parse_k8s_snapshot(self.k8s_payload)
        self.assertEqual(len(snap["running_pods"]), 4)
        self.assertEqual(len(snap["history_pods"]), 1)
        self.assertIn("priorcid001", snap["prior_cid_to_meta"])
        self.assertIn("cid-hist-1", snap["prior_cid_to_meta"])
        self.assertEqual(snap["kata_pod_uids"], {"uid-kata-1"})
        self.assertEqual(snap["vcluster_pod_uids"], {"uid-vc-1"})

        prof_rows = [
            # Attributed by pod_uid + linked_rows=5
            {
                "pod_uid": "uid-app-1",
                "container_id": "containerd://cid-app-1",
                "node_name": "talos-trinity",
                "process_exe": "pop-api",
                "samples_1h": 500,
                "samples_15m": 120,
                "rows_1h": 20,
                "linked_rows_1h": 5,
            },
            # Matched only via container_id (empty pod_uid -> observed but NOT uid-attributed)
            {
                "pod_uid": "",
                "container_id": "cid-vc-1",
                "node_name": "talos-dozer",
                "process_exe": "node",
                "samples_1h": 200,
                "samples_15m": 50,
                "rows_1h": 10,
                "linked_rows_1h": 0,
            },
            # Kata hypervisor on host (empty pod_uid, sandbox cid, exe=cloud-hypervisor)
            {
                "pod_uid": "",
                "container_id": "sandbox-kata-cid-999",
                "node_name": "talos-smith",
                "process_exe": "cloud-hypervisor",
                "samples_1h": 3000,
                "samples_15m": 700,
                "rows_1h": 40,
                "linked_rows_1h": 0,
            },
            # Host kernel / kubelet sample
            {
                "pod_uid": "",
                "container_id": "",
                "node_name": "talos-trinity",
                "process_exe": "kubelet",
                "samples_1h": 1000,
                "samples_15m": 250,
                "rows_1h": 15,
                "linked_rows_1h": 0,
            },
            # Prior incarnation container sample (unmatched running, matched prior)
            {
                "pod_uid": "",
                "container_id": "priorcid001",
                "node_name": "talos-trinity",
                "process_exe": "pop-api",
                "samples_1h": 80,
                "samples_15m": 0,
                "rows_1h": 2,
                "linked_rows_1h": 0,
            },
        ]

        log_rows = [
            {"pod_uid": "uid-app-1", "k8s_ns": "pop", "service_name": "pop-api", "log_rows": 100, "trace_id_rows": 40, "trace_span_rows": 40},
            {"pod_uid": "uid-app-2", "k8s_ns": "siren", "service_name": "lute-core", "log_rows": 50, "trace_id_rows": 20, "trace_span_rows": 20},
            {"pod_uid": "uid-hist-1", "k8s_ns": "siren", "service_name": "lute-backup", "log_rows": 12, "trace_id_rows": 0, "trace_span_rows": 0},
            {"pod_uid": "", "k8s_ns": "", "service_name": "host-agent", "log_rows": 7, "trace_id_rows": 0, "trace_span_rows": 0},
        ]

        trace_rows = [
            # Title-Case 'Server' and 'Client' spans!
            {"pod_uid": "uid-app-1", "k8s_ns": "pop", "service_name": "pop-api", "scope_name": "pop", "span_kind": "Server", "span_count": 30, "unique_traces": 30, "root_spans": 30, "error_spans": 2},
            {"pod_uid": "uid-app-2", "k8s_ns": "siren", "service_name": "lute-core", "scope_name": "coupe/core", "span_kind": "Internal", "span_count": 10, "unique_traces": 4, "root_spans": 0, "error_spans": 1},
            {"pod_uid": "uid-vc-1", "k8s_ns": "vc-seven30", "service_name": "demo-api", "scope_name": "@opentelemetry/instrumentation-http", "span_kind": "Client", "span_count": 15, "unique_traces": 10, "root_spans": 0, "error_spans": 0},
        ]

        # Only uid-app-1 has an ACTUAL log-to-trace join (uid-app-2 had valid IDs, but 0 joins!)
        log_trace_joins = [
            {"pod_uid": "uid-app-1", "joined_log_rows": 35, "joined_traces": 28},
        ]
        # Only uid-app-1 has an ACTUAL profile-to-trace join
        prof_trace_joins = [
            {"pod_uid": "uid-app-1", "container_id": "cid-app-1", "joined_profile_rows": 4, "joined_traces": 4},
        ]
        metric_uid_rows = [
            {"pod_uid": "uid-app-1", "metric_rows": 100, "unique_metrics": 10},
            {"pod_uid": "uid-app-2", "metric_rows": 100, "unique_metrics": 10},
            {"pod_uid": "uid-kata-1", "metric_rows": 50, "unique_metrics": 8},
            {"pod_uid": "uid-vc-1", "metric_rows": 80, "unique_metrics": 10},
        ]

        summary = census.compute_census(
            snapshot=snap,
            prof_rows=prof_rows,
            log_rows=log_rows,
            trace_rows=trace_rows,
            log_trace_joins=log_trace_joins,
            prof_trace_joins=prof_trace_joins,
            metric_uid_rows=metric_uid_rows,
            metric_app_rows=[],
            window_meta={"start": "2026-12-13 04:00:00", "end": "2026-12-13 05:00:00", "minutes": 60},
        )

        # Valid IDs vs actual joins cleanly separated
        cor = summary["correlation_and_joins"]
        self.assertEqual(cor["pods_with_log_trace_id"], 2)
        self.assertEqual(cor["pods_with_log_trace_and_span_id"], 2)
        self.assertEqual(cor["pods_with_actual_log_span_join"], 1)
        self.assertEqual(cor["actual_joined_log_rows"], 35)
        self.assertEqual(cor["profile_rows_with_valid_trace_and_span_id"], 5)
        self.assertEqual(cor["pods_with_actual_profile_span_join"], 1)
        self.assertEqual(cor["direct_four_signal_joined_pods"], 1)

        # Title-case Server/Client/Internal counts
        cov = summary["coverage_by_pod_uid"]
        self.assertEqual(cov["spans_1h"], 3)
        self.assertEqual(cov["server_spans_1h"], 1)
        self.assertEqual(cov["client_spans_1h"], 1)
        self.assertEqual(cov["internal_spans_1h"], 1)

        # Profile breakdown separates host, kata_hypervisor, unmatched_container, prior
        pb = summary["profiles_breakdown"]
        self.assertEqual(pb["container_attributed_samples_1h"], 700)
        self.assertEqual(pb["kata_hypervisor_samples_1h"], 3000)
        self.assertEqual(pb["host_samples_1h"], 1000)
        self.assertEqual(pb["unmatched_container_samples_1h"], 80)
        self.assertEqual(pb["unmatched_prior_or_completed_samples_1h"], 80)

        # Explicit denominators: Kata excluded from profile-eligible pods (3 eligible of 4)
        psig = summary["signal_denominators"]["profiles"]
        self.assertEqual(psig["eligible"], 3)
        self.assertEqual(psig["ineligible_kata_guests"], 1)
        self.assertEqual(psig["observed"], 2)  # uid-app-1 + uid-vc-1 (via cid)
        self.assertEqual(psig["attributed"], 1)  # only uid-app-1 had pod_uid directly
        self.assertEqual(psig["directly_linked"], 1)
        self.assertEqual(psig["missing"], 1)  # uid-app-2 had no profile samples

        # Kata & vCluster environment breakdowns
        self.assertEqual(summary["environment_breakdowns"]["kata"]["running_pods"], 1)
        self.assertEqual(summary["environment_breakdowns"]["kata"]["host_hypervisor_samples_1h"], 3000)
        self.assertEqual(summary["environment_breakdowns"]["vcluster"]["running_pods"], 1)
        self.assertEqual(summary["environment_breakdowns"]["vcluster"]["profiles_1h_observed"], 1)

        # Markdown renders cleanly
        md = census.render_markdown(summary)
        self.assertIn("Aether Four-Signal Observability Census", md)
        self.assertIn("Kata hypervisor", md)
        self.assertIn("Direct four-signal joined pods", md)


if __name__ == "__main__":
    unittest.main()
