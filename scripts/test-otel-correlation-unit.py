#!/usr/bin/env python3
"""Offline unit tests for scripts/test-otel-correlation.py."""

from __future__ import annotations

import contextlib
from copy import deepcopy
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest

MODULE_PATH = Path(__file__).with_name("test-otel-correlation.py")
harness = runpy.run_path(str(MODULE_PATH))


def eval_fixture(fixture, **kwargs):
    bundle = harness["load_bundle_from_docs"]([fixture])
    return harness["evaluate_bundle"](bundle, **kwargs)


def set_attr(attr_list, key, value):
    for item in attr_list:
        if item.get("key") == key:
            item["value"] = {"stringValue": str(value)}
            return
    attr_list.append({"key": key, "value": {"stringValue": str(value)}})


def remove_attr(attr_list, key):
    attr_list[:] = [item for item in attr_list if item.get("key") != key]


class SyntheticBaselineTest(unittest.TestCase):
    def test_synthetic_fixture_is_deterministic_and_passes(self):
        first = harness["build_synthetic_fixture"]()
        second = harness["build_synthetic_fixture"]()
        self.assertEqual(first, second)

        report = eval_fixture(first, require_all_signals=True)
        self.assertTrue(report["passed"], report)
        self.assertEqual(report["missing_signals"], [])

        parentage = report["checks"]["trace_parentage"]["metrics"]
        self.assertEqual(parentage["traces"], 3)
        self.assertEqual(parentage["roots"], 3)
        self.assertIn("public-caddy->home-caddy", parentage["observed_service_edges"])
        self.assertIn("home-caddy->lute-core", parentage["observed_service_edges"])
        self.assertIn("lute-core->lute-worker", parentage["observed_service_edges"])
        self.assertIn("pop-api->lute-core", parentage["observed_service_edges"])

        prof = report["checks"]["profile_span_correlation"]["metrics"]
        self.assertEqual(prof["samples_by_evidence"]["exact_span"], 1)
        self.assertEqual(prof["samples_by_evidence"]["workload_time_approx"], 1)
        self.assertEqual(prof["samples_by_evidence"]["host_process"], 1)
        self.assertEqual(prof["cpu_ns_by_evidence"]["exact_span"], 3 * 52631578)
        self.assertEqual(prof["cpu_ns_by_evidence"]["workload_time_approx"], 52631578)
        self.assertEqual(prof["cpu_ns_by_evidence"]["host_process"], 120000000)
        self.assertEqual(prof["spans_with_exact_profile"], 1)
        self.assertEqual(prof["spans_with_approx_profile_only"], 1)
        self.assertEqual(prof["spans_with_no_sample"], 7)

        logs = report["checks"]["trace_and_log_ids"]["metrics"]
        self.assertEqual(logs["request_logs_total"], 4)
        self.assertEqual(logs["request_logs_linked"], 4)
        self.assertEqual(logs["non_request_logs_total"], 1)
        self.assertEqual(logs["non_request_logs_linked"], 0)


class TraceParentageTest(unittest.TestCase):
    def test_orphan_parent_fails(self):
        fix = harness["build_synthetic_fixture"]()
        fix["resourceSpans"][1]["scopeSpans"][0]["spans"][0]["parentSpanId"] = "deadbeef12345678"
        report = eval_fixture(fix)
        self.assertFalse(report["passed"])
        self.assertFalse(report["checks"]["trace_parentage"]["passed"])
        self.assertTrue(any("orphan" in f for f in report["checks"]["trace_parentage"]["failures"]))

    def test_self_parent_and_cycle_fail(self):
        fix = harness["build_synthetic_fixture"]()
        span = fix["resourceSpans"][0]["scopeSpans"][0]["spans"][0]
        span["parentSpanId"] = span["spanId"]
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_parentage"]["passed"])
        failures = "\n".join(report["checks"]["trace_parentage"]["failures"])
        self.assertIn("self-parented", failures)
        self.assertIn("no root span", failures)

    def test_multiple_roots_in_same_trace_fail(self):
        fix = harness["build_synthetic_fixture"]()
        # Removing parentSpanId on home-caddy creates two roots in trace-public-ok
        fix["resourceSpans"][1]["scopeSpans"][0]["spans"][0].pop("parentSpanId")
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_parentage"]["passed"])
        self.assertTrue(
            any("multiple root spans" in f for f in report["checks"]["trace_parentage"]["failures"])
        )

    def test_negative_duration_fails(self):
        fix = harness["build_synthetic_fixture"]()
        span = fix["resourceSpans"][0]["scopeSpans"][0]["spans"][0]
        span["endTimeUnixNano"] = str(int(span["startTimeUnixNano"]) - 1000)
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_parentage"]["passed"])
        self.assertTrue(
            any("endTimeUnixNano < startTimeUnixNano" in f for f in report["checks"]["trace_parentage"]["failures"])
        )

    def test_cross_tenant_parent_link_fails(self):
        fix = harness["build_synthetic_fixture"]()
        set_attr(fix["resourceSpans"][3]["resource"]["attributes"], "tenant.id", "other-tenant")
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_parentage"]["passed"])
        self.assertTrue(
            any("cross-tenant" in f for f in report["checks"]["trace_parentage"]["failures"])
        )


class HttpDuplicateDetectionTest(unittest.TestCase):
    def test_sdk_and_obi_duplicate_server_spans_fail(self):
        fix = harness["build_synthetic_fixture"]()
        lute_res = fix["resourceSpans"][2]
        orig = deepcopy(lute_res["scopeSpans"][0]["spans"][0])
        obi_dup = deepcopy(orig)
        obi_dup["spanId"] = "aabbccdd11223344"
        obi_dup["attributes"] = [
            {"key": "http.request.method", "value": {"stringValue": "GET"}},
            {"key": "url.path", "value": {"stringValue": "/v1/albums/42"}},
            {"key": "http.response.status_code", "value": {"intValue": "200"}},
        ]
        lute_res["scopeSpans"].append(
            {"scope": {"name": "opentelemetry-ebpf-instrumentation"}, "spans": [obi_dup]}
        )
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["http_duplicate_detection"]["passed"])
        self.assertEqual(report["checks"]["http_duplicate_detection"]["metrics"]["duplicate_pairs"], 1)

    def test_nested_double_middleware_server_spans_fail(self):
        fix = harness["build_synthetic_fixture"]()
        lute_spans = fix["resourceSpans"][2]["scopeSpans"][0]["spans"]
        nested = deepcopy(lute_spans[0])
        nested["spanId"] = "11223344aabbccdd"
        nested["parentSpanId"] = lute_spans[0]["spanId"]
        lute_spans.append(nested)
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["http_duplicate_detection"]["passed"])

    def test_overlapping_duplicate_client_spans_fail(self):
        fix = harness["build_synthetic_fixture"]()
        lute_spans = fix["resourceSpans"][2]["scopeSpans"][0]["spans"]
        dup_cli = deepcopy(lute_spans[1])
        dup_cli["spanId"] = "5566778899aabbcc"
        lute_spans.append(dup_cli)
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["http_duplicate_detection"]["passed"])

    def test_sequential_non_overlapping_http_client_retry_passes(self):
        fix = harness["build_synthetic_fixture"]()
        lute_spans = fix["resourceSpans"][2]["scopeSpans"][0]["spans"]
        retry = deepcopy(lute_spans[1])
        retry["spanId"] = "5566778899aabbcd"
        retry["startTimeUnixNano"] = str(int(lute_spans[1]["endTimeUnixNano"]) + 2_000_000)
        retry["endTimeUnixNano"] = str(int(lute_spans[1]["endTimeUnixNano"]) + 10_000_000)
        lute_spans.append(retry)
        report = eval_fixture(fix)
        self.assertTrue(report["checks"]["http_duplicate_detection"]["passed"], report)


class TraceAndLogIdsTest(unittest.TestCase):
    def test_all_zero_log_trace_id_fails(self):
        fix = harness["build_synthetic_fixture"]()
        # Simulate Hubble-style all-zero traceId on a non-request log
        fix["resourceLogs"][2]["scopeLogs"][0]["logRecords"][0]["traceId"] = "0" * 32
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_and_log_ids"]["passed"])
        self.assertEqual(report["checks"]["trace_and_log_ids"]["metrics"]["invalid_log_ids"], 1)

    def test_malformed_and_unmatched_log_ids_fail(self):
        fix = harness["build_synthetic_fixture"]()
        lute_logs = fix["resourceLogs"][1]["scopeLogs"][0]["logRecords"]
        lute_logs[0]["traceId"] = "not-hex"
        lute_logs[1]["traceId"] = "f" * 32
        lute_logs[2]["spanId"] = "1234567890abcdef"
        report = eval_fixture(fix)
        check = report["checks"]["trace_and_log_ids"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["invalid_log_ids"], 1)
        self.assertEqual(check["metrics"]["unmatched_log_links"], 2)

    def test_span_id_without_trace_id_fails(self):
        fix = harness["build_synthetic_fixture"]()
        log = fix["resourceLogs"][1]["scopeLogs"][0]["logRecords"][0]
        log.pop("traceId")
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_and_log_ids"]["passed"])
        self.assertTrue(
            any("without traceId" in f for f in report["checks"]["trace_and_log_ids"]["failures"])
        )

    def test_request_log_missing_trace_id_fails(self):
        fix = harness["build_synthetic_fixture"]()
        log = fix["resourceLogs"][1]["scopeLogs"][0]["logRecords"][0]
        log.pop("traceId")
        log.pop("spanId")
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_and_log_ids"]["passed"])
        self.assertTrue(
            any("missing traceId" in f for f in report["checks"]["trace_and_log_ids"]["failures"])
        )

    def test_cross_service_log_link_fails(self):
        fix = harness["build_synthetic_fixture"]()
        pub_span_id = fix["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["spanId"]
        # lute-core log pointing to public-caddy's spanId
        fix["resourceLogs"][1]["scopeLogs"][0]["logRecords"][0]["spanId"] = pub_span_id
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["trace_and_log_ids"]["passed"])
        self.assertTrue(
            any("does not match linked span service" in f for f in report["checks"]["trace_and_log_ids"]["failures"])
        )


class MetricExemplarLookupTest(unittest.TestCase):
    def test_all_zero_and_missing_exemplars_fail(self):
        fix = harness["build_synthetic_fixture"]()
        dps = fix["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["histogram"]["dataPoints"]
        dps[0]["exemplars"][0]["traceId"] = "0" * 32
        dps[1]["exemplars"][0].pop("traceId")
        report = eval_fixture(fix)
        check = report["checks"]["metric_exemplar_lookup"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["invalid"], 1)
        self.assertEqual(check["metrics"]["missing"], 1)

    def test_aged_out_vs_unmatched_exemplars(self):
        fix = harness["build_synthetic_fixture"]()
        dps = fix["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["histogram"]["dataPoints"]
        # Aged-out: 3 hours older than earliest span (default window is 2h)
        ex0 = dps[0]["exemplars"][0]
        ex0["traceId"] = "a" * 32
        ex0["timeUnixNano"] = str(int(ex0["timeUnixNano"]) - 3 * 3600 * 1_000_000_000)
        # Unmatched: inside active trace window
        ex1 = dps[1]["exemplars"][0]
        ex1["traceId"] = "b" * 32

        report = eval_fixture(fix)
        check = report["checks"]["metric_exemplar_lookup"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["aged_out"], 1)
        self.assertEqual(check["metrics"]["unmatched"], 1)

        # If only aged-out exists and allow_aged_out_exemplars=True, it warns instead of failing
        fix2 = harness["build_synthetic_fixture"]()
        ex_old = fix2["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["histogram"]["dataPoints"][0]["exemplars"][0]
        ex_old["traceId"] = "a" * 32
        ex_old["timeUnixNano"] = str(int(ex_old["timeUnixNano"]) - 3 * 3600 * 1_000_000_000)
        report_warn = eval_fixture(fix2, allow_aged_out_exemplars=True)
        self.assertTrue(report_warn["checks"]["metric_exemplar_lookup"]["passed"])
        self.assertEqual(report_warn["checks"]["metric_exemplar_lookup"]["metrics"]["aged_out"], 1)
        self.assertEqual(len(report_warn["checks"]["metric_exemplar_lookup"]["warnings"]), 1)

    def test_forbidden_metric_dimension_fails(self):
        fix = harness["build_synthetic_fixture"]()
        dp = fix["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["histogram"]["dataPoints"][0]
        dp["attributes"].append({"key": "k8s.pod.uid", "value": {"stringValue": "uid-123"}})
        dp["attributes"].append({"key": "url.full", "value": {"stringValue": "https://example/123"}})
        report = eval_fixture(fix)
        check = report["checks"]["metric_exemplar_lookup"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["forbidden_dimensions"], 2)


class ProfileCorrelationTest(unittest.TestCase):
    def test_stale_cross_request_profile_link_fails(self):
        fix = harness["build_synthetic_fixture"]()
        sample = fix["resourceProfiles"][0]["scopeProfiles"][0]["profiles"][0]["samples"][0]
        # Shift sample timestamp 2 seconds past the span end
        sample["timestampsUnixNano"] = [str(int(sample["timestampsUnixNano"][0]) + 2_000_000_000)]
        report = eval_fixture(fix)
        check = report["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("stale or cross-request" in f for f in check["failures"]))

    def test_cross_container_identity_mismatch_on_exact_link_fails(self):
        fix = harness["build_synthetic_fixture"]()
        set_attr(
            fix["resourceProfiles"][0]["resource"]["attributes"],
            "container.id",
            "cri-containerd-different-container",
        )
        report = eval_fixture(fix)
        check = report["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("container.id mismatch" in f for f in check["failures"]))

    def test_approximate_sample_labeled_exact_fails(self):
        fix = harness["build_synthetic_fixture"]()
        # Sample 1 has linkIndex=0 (no link); point its attributeIndices to exact_span (index 0)
        sample_approx = fix["resourceProfiles"][0]["scopeProfiles"][0]["profiles"][0]["samples"][1]
        sample_approx["attributeIndices"] = [0]
        report = eval_fixture(fix)
        check = report["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("unlinked/approximate sample labeled as exact" in f for f in check["failures"]))

    def test_same_trace_link_is_distinguished_from_exact_span(self):
        fix = harness["build_synthetic_fixture"]()
        # Remove spanId from linkTable[1] and drop exact_span claim
        fix["dictionary"]["linkTable"][1].pop("spanId")
        sample = fix["resourceProfiles"][0]["scopeProfiles"][0]["profiles"][0]["samples"][0]
        sample["attributeIndices"] = []
        report = eval_fixture(fix)
        check = report["checks"]["profile_span_correlation"]
        self.assertTrue(check["passed"], check)
        self.assertEqual(check["metrics"]["samples_by_evidence"]["same_trace"], 1)
        self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

        # Claiming exact_span on a trace-only link must fail
        sample["attributeIndices"] = [0]
        report_bad = eval_fixture(fix)
        self.assertFalse(report_bad["checks"]["profile_span_correlation"]["passed"])

    def test_hypervisor_stack_attributed_to_guest_fails(self):
        fix = harness["build_synthetic_fixture"]()
        # Inject hypervisor executable on a linked container profile
        fix["resourceProfiles"][0]["resource"]["attributes"].append(
            {"key": "process.executable.name", "value": {"stringValue": "qemu-system-x86_64"}}
        )
        report = eval_fixture(fix)
        check = report["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("hypervisor" in f for f in check["failures"]))

    def test_dangling_and_zero_profile_links_fail(self):
        fix = harness["build_synthetic_fixture"]()
        fix["dictionary"]["linkTable"][1]["traceId"] = "0" * 32
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["profile_span_correlation"]["passed"])

        fix2 = harness["build_synthetic_fixture"]()
        fix2["dictionary"]["linkTable"][1]["spanId"] = "deadbeefdeadbeef"
        report2 = eval_fixture(fix2)
        self.assertFalse(report2["checks"]["profile_span_correlation"]["passed"])


class ProfileLinkStrictnessTest(unittest.TestCase):
    def _profile(self, fix):
        return fix["resourceProfiles"][0]["scopeProfiles"][0]["profiles"][0]["samples"]

    def test_right_span_id_wrong_trace_id_fails(self):
        fix = harness["build_synthetic_fixture"]()
        other = fix["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["traceId"]
        link = fix["dictionary"]["linkTable"][1]
        if other == link["traceId"]:
            other = "e" * 32
        link["traceId"] = other
        check = eval_fixture(fix)["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

    def test_span_id_without_trace_id_fails(self):
        fix = harness["build_synthetic_fixture"]()
        fix["dictionary"]["linkTable"][1].pop("traceId")
        check = eval_fixture(fix)["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

    def test_out_of_range_link_index_fails(self):
        for bad in (99, -1):
            fix = harness["build_synthetic_fixture"]()
            self._profile(fix)[0]["linkIndex"] = bad
            check = eval_fixture(fix)["checks"]["profile_span_correlation"]
            self.assertFalse(check["passed"])
            self.assertTrue(any("out of bounds" in f for f in check["failures"]))

    def test_sample_ids_conflicting_with_link_table_fail(self):
        fix = harness["build_synthetic_fixture"]()
        self._profile(fix)[0]["spanId"] = "1111111111111111"
        check = eval_fixture(fix)["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("conflicts with linkTable" in f for f in check["failures"]))
        self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

    def test_disjoint_half_links_never_form_an_exact_match(self):
        for field in ("spanId", "traceId"):
            with self.subTest(field=field):
                fix = harness["build_synthetic_fixture"]()
                self._profile(fix)[0][field] = fix["dictionary"]["linkTable"][1].pop(field)
                check = eval_fixture(fix)["checks"]["profile_span_correlation"]
                self.assertFalse(check["passed"])
                self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

    def test_sample_before_span_start_is_not_exact(self):
        fix = harness["build_synthetic_fixture"]()
        s = self._profile(fix)[0]
        s["timestampsUnixNano"] = [str(int(s["timestampsUnixNano"][0]) - 2_000_000_000)]
        check = eval_fixture(fix)["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["samples_by_evidence"]["exact_span"], 0)

    def test_trace_only_stale_link_fails(self):
        fix = harness["build_synthetic_fixture"]()
        fix["dictionary"]["linkTable"][1].pop("spanId")
        s = self._profile(fix)[0]
        s["attributeIndices"] = []
        s["timestampsUnixNano"] = [str(int(s["timestampsUnixNano"][0]) + 3600 * 1_000_000_000)]
        check = eval_fixture(fix)["checks"]["profile_span_correlation"]
        self.assertFalse(check["passed"])
        self.assertTrue(any("stale trace link" in f for f in check["failures"]))

    def test_approximate_evidence_never_counts_as_exact(self):
        fix = harness["build_synthetic_fixture"]()
        m = eval_fixture(fix)["checks"]["profile_span_correlation"]["metrics"]
        self.assertEqual(m["samples_by_evidence"]["exact_span"], 1)
        self.assertEqual(m["spans_with_exact_profile"], 1)
        self.assertEqual(m["spans_with_approx_profile_only"], 1)


class IdentityValidationTest(unittest.TestCase):
    def test_missing_pod_uid_and_workload_fail(self):
        fix = harness["build_synthetic_fixture"]()
        attrs = fix["resourceSpans"][2]["resource"]["attributes"]
        remove_attr(attrs, "k8s.pod.uid")
        remove_attr(attrs, "k8s.deployment.name")
        report = eval_fixture(fix)
        check = report["checks"]["identity_validation"]
        self.assertFalse(check["passed"])
        self.assertGreaterEqual(check["metrics"]["missing_pod_uid"], 1)
        self.assertTrue(any("missing stable workload name" in f for f in check["failures"]))

    def test_unknown_and_slash_fallback_service_names_fail(self):
        fix = harness["build_synthetic_fixture"]()
        set_attr(fix["resourceSpans"][0]["resource"]["attributes"], "service.name", "unknown_service:go")
        set_attr(fix["resourceSpans"][1]["resource"]["attributes"], "service.name", "siren/lute-core-xyz")
        report = eval_fixture(fix)
        check = report["checks"]["identity_validation"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["unknown_service"], 1)
        self.assertEqual(check["metrics"]["fallback_service_name"], 1)

    def test_missing_container_id_on_k8s_profile_fails_unless_in_samples(self):
        fix = harness["build_synthetic_fixture"]()
        remove_attr(fix["resourceProfiles"][0]["resource"]["attributes"], "container.id")
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["identity_validation"]["passed"])

        # Supplying container.id via dictionary.attributeTable on samples satisfies association
        fix["dictionary"]["stringTable"].append("container.id")
        key_idx = len(fix["dictionary"]["stringTable"]) - 1
        fix["dictionary"]["attributeTable"].append(
            {"keyStrindex": key_idx, "value": {"stringValue": "cri-containerd-lute00000000000000000000000000000000000000000001"}}
        )
        attr_idx = len(fix["dictionary"]["attributeTable"]) - 1
        for sample in fix["resourceProfiles"][0]["scopeProfiles"][0]["profiles"][0]["samples"]:
            sample.setdefault("attributeIndices", []).append(attr_idx)
        report_ok = eval_fixture(fix)
        self.assertTrue(report_ok["checks"]["identity_validation"]["passed"], report_ok)

    def test_host_process_carrying_pod_uid_fails(self):
        fix = harness["build_synthetic_fixture"]()
        fix["resourceProfiles"][1]["resource"]["attributes"].append(
            {"key": "k8s.pod.uid", "value": {"stringValue": "wrong-profiler-pod-uid"}}
        )
        report = eval_fixture(fix)
        self.assertFalse(report["checks"]["identity_validation"]["passed"])
        self.assertTrue(
            any("host process" in f and "k8s.pod.uid" in f for f in report["checks"]["identity_validation"]["failures"])
        )


class RedactionTest(unittest.TestCase):
    def test_marker_leaks_across_all_signals_fail(self):
        fix = harness["build_synthetic_fixture"]()
        # 1. Span attribute URL query
        fix["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["attributes"].append(
            {"key": "url.full", "value": {"stringValue": "https://aether.invalid/v1?k=AETHER_REDACT_MARKER_URL"}}
        )
        # 2. Exception event text
        fix["resourceSpans"][2]["scopeSpans"][0]["spans"][2]["events"][0]["attributes"].append(
            {"key": "exception.stacktrace", "value": {"stringValue": "boom TEST_SQL_SECRET_99"}}
        )
        # 3. Log body
        fix["resourceLogs"][1]["scopeLogs"][0]["logRecords"][0]["body"] = {
            "stringValue": "leaked SYNTHETIC_SECRET_BODY"
        }
        # 4. Profile stringTable
        fix["dictionary"]["stringTable"].append("arg=TEST_ENV_SECRET_42")
        # 5. Sensitive process env & GenAI prompt attributes
        fix["resourceSpans"][2]["scopeSpans"][0]["spans"][0]["attributes"].extend(
            [
                {"key": "process.environment_variable.DB_PASS", "value": {"stringValue": "hunter2"}},
                {"key": "gen_ai.prompt", "value": {"stringValue": "private user prompt"}},
                {"key": "http.request.header.authorization", "value": {"stringValue": "Bearer supersecrettoken12345"}},
            ]
        )

        report = eval_fixture(fix)
        check = report["checks"]["redaction_of_test_markers"]
        self.assertFalse(check["passed"])
        self.assertEqual(check["metrics"]["marker_leaks"], 4)
        self.assertGreaterEqual(check["metrics"]["sensitive_attr_leaks"], 3)


class OperatorCliTest(unittest.TestCase):
    def _run_cli(self, argv):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = harness["main"](argv)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_default_synthetic_cli_passes(self):
        code, out, err = self._run_cli(["--json"])
        self.assertEqual(code, 0, err)
        parsed = json.loads(out)
        self.assertTrue(parsed["passed"])

    def test_write_fixture_dir_and_verify_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            fixture_dir = Path(tmp) / "bundle"
            code, _, err = self._run_cli(["--write-fixture", str(fixture_dir)])
            self.assertEqual(code, 0, err)
            self.assertTrue((fixture_dir / "traces.json").exists())
            self.assertTrue((fixture_dir / "profiles.json").exists())

            code2, out2, err2 = self._run_cli(
                ["--fixture", str(fixture_dir), "--require-all-signals", "--json"]
            )
            self.assertEqual(code2, 0, err2)
            self.assertTrue(json.loads(out2)["passed"])

    def test_ndjson_per_signal_flags_and_custom_redaction_marker(self):
        fix = harness["build_synthetic_fixture"]()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Write NDJSON with two separate trace batches
            t_path = root / "traces.ndjson"
            t_path.write_text(
                json.dumps({"resourceSpans": fix["resourceSpans"][:2]})
                + "\n"
                + json.dumps({"resourceSpans": fix["resourceSpans"][2:]})
                + "\n",
                encoding="utf-8",
            )
            l_path = root / "logs.json"
            l_path.write_text(json.dumps({"resourceLogs": fix["resourceLogs"]}), encoding="utf-8")

            # Partial fixture (traces + logs) passes without --require-all-signals
            code, out, err = self._run_cli(["--traces", str(t_path), "--logs", str(l_path), "--json"])
            self.assertEqual(code, 0, err)
            parsed = json.loads(out)
            self.assertTrue(parsed["passed"])
            self.assertEqual(parsed["missing_signals"], ["metrics", "profiles"])

            # Fails with --require-all-signals
            code_req, _, _ = self._run_cli(
                ["--traces", str(t_path), "--logs", str(l_path), "--require-all-signals"]
            )
            self.assertEqual(code_req, 1)

            # Custom operator redaction marker fails when present in logs
            code_marker, out_marker, _ = self._run_cli(
                [
                    "--traces",
                    str(t_path),
                    "--logs",
                    str(l_path),
                    "--redaction-marker",
                    "handled public request",
                    "--json",
                ]
            )
            self.assertEqual(code_marker, 1)
            self.assertFalse(json.loads(out_marker)["checks"]["redaction_of_test_markers"]["passed"])

    def test_empty_and_missing_fixtures_return_expected_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "empty.json"
            empty.write_text("{}", encoding="utf-8")
            code, _, _ = self._run_cli(["--fixture", str(empty)])
            self.assertEqual(code, 1)

            code_missing, _, err = self._run_cli(["--fixture", str(Path(tmp) / "nope.json")])
            self.assertEqual(code_missing, 2)
            self.assertIn("not found", err)


if __name__ == "__main__":
    unittest.main()
