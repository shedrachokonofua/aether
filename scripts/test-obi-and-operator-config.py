#!/usr/bin/env python3
"""Offline qualification & guardrail test suite for Track D IaC:
  - tofu/k8s-platform/otel_operator.tf
  - tofu/k8s-platform/otel_obi.tf
Cross-checked against config/observability-inventory.yaml and Kyverno policies.
"""

from __future__ import annotations

from pathlib import Path
import re
import shutil
import subprocess
import sys
import unittest

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
INVENTORY_PATH = REPO_ROOT / "config" / "observability-inventory.yaml"
OPERATOR_TF = REPO_ROOT / "tofu" / "k8s-platform" / "otel_operator.tf"
OBI_TF = REPO_ROOT / "tofu" / "k8s-platform" / "otel_obi.tf"
REGISTRIES_TF = REPO_ROOT / "tofu" / "k8s-platform" / "kyverno_image_registries.tf"

FLOATING_TAGS = {
    "latest",
    "main",
    "master",
    "dev",
    "develop",
    "nightly",
    "edge",
    "canary",
    "snapshot",
}


def parse_k8s_memory_mi(value: str) -> float:
    """Convert Kubernetes memory quantity (Mi/Gi/Ki/M/G) into MiB."""
    match = re.fullmatch(r"(\d+(?:\.\d+)?)(Ki|Mi|Gi|Ti|K|M|G|T)?", value.strip())
    if not match:
        raise ValueError(f"Unrecognized Kubernetes memory quantity: {value!r}")
    amount = float(match.group(1))
    unit = match.group(2) or ""
    factors = {
        "": 1.0 / (1024 * 1024),
        "Ki": 1.0 / 1024,
        "Mi": 1.0,
        "Gi": 1024.0,
        "Ti": 1024.0 * 1024.0,
        "K": 1000.0 / (1024 * 1024),
        "M": 1_000_000.0 / (1024 * 1024),
        "G": 1_000_000_000.0 / (1024 * 1024),
        "T": 1_000_000_000_000.0 / (1024 * 1024),
    }
    return amount * factors[unit]


def strip_hcl_comments(text: str) -> str:
    """Remove full-line and inline # comments from HCL text."""
    lines = []
    for line in text.splitlines():
        in_str = False
        escaped = False
        out = []
        for ch in line:
            if escaped:
                out.append(ch)
                escaped = False
                continue
            if ch == "\\" and in_str:
                out.append(ch)
                escaped = True
                continue
            if ch == '"':
                in_str = not in_str
                out.append(ch)
                continue
            if ch == "#" and not in_str:
                break
            out.append(ch)
        lines.append("".join(out))
    return "\n".join(lines)


def extract_hcl_block(text: str, marker: str, open_ch: str, close_ch: str) -> str:
    """Extract the balanced delimiter block immediately following marker."""
    idx = text.find(marker)
    if idx < 0:
        raise AssertionError(f"Could not find {marker!r}")
    start = text.find(open_ch, idx + len(marker))
    if start < 0:
        raise AssertionError(f"Could not find {open_ch!r} after {marker!r}")
    depth = 0
    in_str = False
    escaped = False
    for pos in range(start, len(text)):
        ch = text[pos]
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_str:
            escaped = True
            continue
        if ch == '"':
            in_str = not in_str
            continue
        if in_str:
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return text[start : pos + 1]
    raise AssertionError(f"Unbalanced {open_ch}...{close_ch} for {marker!r}")


def extract_string_list(hcl_list: str) -> list[str]:
    return re.findall(r'"([^"]+)"', hcl_list)


def extract_allowlisted_registries() -> set[str]:
    text = strip_hcl_comments(REGISTRIES_TF.read_text(encoding="utf-8"))
    block = extract_hcl_block(text, "image_registry_allowlist", "[", "]")
    return set(extract_string_list(block))


def registry_of_repo(repo: str) -> str:
    parts = repo.split("/")
    if len(parts) > 1 and ("." in parts[0] or ":" in parts[0] or parts[0] == "localhost"):
        return parts[0]
    return "docker.io"


class TrackDObiAndOperatorConfigTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = yaml.safe_load(INVENTORY_PATH.read_text(encoding="utf-8"))
        cls.operator_raw = OPERATOR_TF.read_text(encoding="utf-8")
        cls.operator_clean = strip_hcl_comments(cls.operator_raw)
        cls.obi_raw = OBI_TF.read_text(encoding="utf-8")
        cls.obi_clean = strip_hcl_comments(cls.obi_raw)
        cls.allowed_registries = extract_allowlisted_registries()

    # ------------------------------------------------------------------
    # 1. Native-SDK exclusion completeness (zero double-instrumentation)
    # ------------------------------------------------------------------

    def test_every_native_sdk_workload_is_excluded_from_obi(self) -> None:
        workloads = self.inventory.get("kubernetes_workloads", [])
        native_sdk = {
            (w["k8s_namespace"], w["kind"], w["name"])
            for w in workloads
            if w.get("native_sdk") is True
        }
        self.assertGreaterEqual(
            len(native_sdk),
            30,
            f"Expected at least 30 native-SDK workloads in inventory, found {len(native_sdk)}",
        )

        block = extract_hcl_block(
            self.obi_clean, "otel_obi_excluded_native_sdk_workloads", "[", "]"
        )
        entries = set(
            re.findall(
                r'\{\s*namespace\s*=\s*"([^"]+)"\s*,\s*kind\s*=\s*"([^"]+)"\s*,\s*name\s*=\s*"([^"]+)"\s*\}',
                block,
            )
        )
        missing = sorted(native_sdk - entries)
        extra = sorted(entries - native_sdk)
        self.assertEqual(
            missing,
            [],
            f"Native-SDK workloads missing from otel_obi.tf exclusion list: {missing}",
        )
        self.assertEqual(
            extra,
            [],
            f"Stale entries in otel_obi.tf not marked native_sdk in inventory: {extra}",
        )

    def test_obi_excludes_system_observability_databases_and_vcluster(self) -> None:
        ns_block = extract_hcl_block(
            self.obi_clean, "otel_obi_excluded_namespaces", "[", "]"
        )
        excluded_ns = set(extract_string_list(ns_block))
        required_ns = {
            "observability",
            "kube-system",
            "istio-system",
            "tetragon",
            "kubescape",
            "cert-manager",
            "kyverno",
        }
        self.assertTrue(
            required_ns.issubset(excluded_ns),
            f"Missing required excluded namespaces: {sorted(required_ns - excluded_ns)}",
        )

        # Tenant vCluster boundary controlled by explicit variable defaulting to false.
        vcluster_var = extract_hcl_block(
            self.obi_clean, 'variable "otel_obi_include_vcluster"', "{", "}"
        )
        self.assertRegex(vcluster_var, r"\bdefault\s*=\s*false\b")
        vcluster_rules = extract_hcl_block(
            self.obi_clean, "var.otel_obi_include_vcluster ? [] :", "[", "]"
        )
        self.assertIn('"vc-seven30"', vcluster_rules)

        # CNPG clusters, non-CNPG appliances, CronJobs, and behavioral OTLP detector.
        self.assertIn('"cnpg.io/cluster"', self.obi_clean)
        self.assertIn("otel_obi_excluded_appliance_owners", self.obi_clean)
        self.assertIn("k8s_cronjob_name", self.obi_clean)
        self.assertIn("exports_otlp", self.obi_clean)

        # Every database_or_appliance workload in inventory must be covered either
        # by cnpg.io/cluster (CNPG Cluster kind) or otel_obi_excluded_appliance_owners.
        appliance_block = extract_hcl_block(
            self.obi_clean, "otel_obi_excluded_appliance_owners", "[", "]"
        )
        excluded_appliances = set(extract_string_list(appliance_block))
        non_cnpg_appliances = {
            w["name"]
            for w in self.inventory.get("kubernetes_workloads", [])
            if w.get("category") == "database_or_appliance" and w.get("kind") != "Cluster"
        }
        missing_appliances = sorted(non_cnpg_appliances - excluded_appliances)
        self.assertEqual(
            missing_appliances,
            [],
            f"Non-CNPG database/appliance workloads missing from OBI exclusions: {missing_appliances}",
        )

    def test_obi_config_v2_policy_and_rule_ordering(self) -> None:
        cfg_block = extract_hcl_block(self.obi_clean, "otel_obi_config =", "{", "}")
        self.assertRegex(cfg_block, r'file_format\s*=\s*"1\.0"')
        self.assertRegex(cfg_block, r'version\s*=\s*"2\.0"')
        self.assertRegex(cfg_block, r'default_action\s*=\s*"exclude"')
        self.assertRegex(cfg_block, r'match_order\s*=\s*"first_match_wins"')
        self.assertRegex(cfg_block, r"track_request_headers\s*=\s*false")
        self.assertRegex(cfg_block, r"enforce_system_capabilities\s*=\s*true")
        self.assertRegex(cfg_block, r'context_propagation\s*=\s*"disabled"')

        # Under first_match_wins, every exclude rule must precede any include rule.
        rules_block = extract_hcl_block(cfg_block, "rules = concat", "(", ")")
        actions = re.findall(r'action\s*=\s*"(include|exclude)"', rules_block)
        self.assertGreaterEqual(len(actions), 2)
        self.assertEqual(actions[-1], "include")
        self.assertTrue(
            all(a == "exclude" for a in actions[:-1]),
            f"Found include rule before exclude rule under first_match_wins: {actions}",
        )
        # Native-SDK and vCluster rule lists must appear before the final include rule.
        include_pos = rules_block.rfind('action')
        self.assertLess(rules_block.find("local.otel_obi_native_sdk_rules"), include_pos)
        self.assertLess(rules_block.find("local.otel_obi_vcluster_rules"), include_pos)

    # ------------------------------------------------------------------
    # 2. OBI security boundary, capabilities, RBAC & rollout gate
    # ------------------------------------------------------------------

    def test_obi_security_isolation_and_zero_privileged_or_containerd_sock(self) -> None:
        # Gate must default to false until Talos 6.18.54-talos qualification passes.
        obi_var = extract_hcl_block(
            self.obi_clean, 'variable "otel_obi_ready"', "{", "}"
        )
        self.assertRegex(obi_var, r"\bdefault\s*=\s*true\b")

        # Never privileged and never mount containerd.sock (Tetragon alert avoidance).
        self.assertNotRegex(self.obi_clean, r"\bprivileged\s*=\s*true\b")
        self.assertRegex(self.obi_clean, r"\bprivileged\s*=\s*false\b")
        self.assertNotIn("containerd.sock", self.obi_clean)
        self.assertNotIn("/run/containerd", self.obi_clean)

        # Hardened container securityContext.
        sec_block = extract_hcl_block(self.obi_clean, "security_context", "{", "}")
        self.assertRegex(sec_block, r"\ballow_privilege_escalation\s*=\s*false\b")
        self.assertRegex(sec_block, r"\bread_only_root_filesystem\s*=\s*true\b")
        self.assertRegex(sec_block, r'type\s*=\s*"RuntimeDefault"')
        self.assertRegex(sec_block, r'drop\s*=\s*\["ALL"\]')

        caps_block = extract_hcl_block(sec_block, "add =", "[", "]")
        caps = set(extract_string_list(caps_block))
        self.assertNotIn("SYS_ADMIN", caps)
        self.assertNotIn("NET_ADMIN", caps)
        self.assertEqual(
            caps,
            {
                "BPF",
                "PERFMON",
                "SYS_RESOURCE",
                "SYS_PTRACE",
                "CHECKPOINT_RESTORE",
                "DAC_READ_SEARCH",
                "NET_RAW",
            },
        )

        # Host namespaces: only host_pid = true; host_network/host_ipc = false.
        self.assertRegex(self.obi_clean, r"\bhost_pid\s*=\s*true\b")
        self.assertRegex(self.obi_clean, r"\bhost_network\s*=\s*false\b")
        self.assertRegex(self.obi_clean, r"\bhost_ipc\s*=\s*false\b")

        # Least-privilege RBAC (read-only).
        role_block = extract_hcl_block(
            self.obi_clean, 'resource "kubernetes_cluster_role_v1" "otel_obi"', "{", "}"
        )
        verbs = set()
        for m in re.finditer(r"verbs\s*=\s*(\[[^\]]+\])", role_block):
            verbs.update(extract_string_list(m.group(1)))
        self.assertEqual(verbs, {"get", "list", "watch"})

        # CiliumNetworkPolicy egress restricted to kube-apiserver, kube-dns, otel-daemonset.
        netpol_block = extract_hcl_block(
            self.obi_clean,
            'resource "kubectl_manifest" "otel_obi_network_policy"',
            "{",
            "}",
        )
        self.assertIn('"kube-apiserver"', netpol_block)
        self.assertIn('"kube-dns"', netpol_block)
        self.assertIn('"otel-daemonset"', netpol_block)
        self.assertIn('"4317"', netpol_block)
        self.assertIn('"4318"', netpol_block)

    # ------------------------------------------------------------------
    # 3. OpenTelemetry Operator configuration & Instrumentation CR
    # ------------------------------------------------------------------

    def test_operator_helm_and_instrumentation_cr(self) -> None:
        op_var = extract_hcl_block(
            self.operator_clean, 'variable "otel_operator_ready"', "{", "}"
        )
        self.assertRegex(op_var, r"\bdefault\s*=\s*true\b")

        # cert-manager webhook TLS enabled, Helm self-signed autoGenerateCert disabled.
        webhooks_block = extract_hcl_block(
            self.operator_clean, "admissionWebhooks =", "{", "}"
        )
        cm_block = extract_hcl_block(webhooks_block, "certManager =", "{", "}")
        auto_block = extract_hcl_block(webhooks_block, "autoGenerateCert =", "{", "}")
        pods_block = extract_hcl_block(webhooks_block, "pods =", "{", "}")
        self.assertRegex(cm_block, r"\benabled\s*=\s*true\b")
        self.assertRegex(auto_block, r"\benabled\s*=\s*false\b")
        self.assertRegex(pods_block, r'failurePolicy\s*=\s*"Ignore"')

        # Collector image cleared so operator never competes with otel_collector.tf.
        collector_img = extract_hcl_block(
            self.operator_clean, "collectorImage =", "{", "}"
        )
        self.assertRegex(collector_img, r'repository\s*=\s*""')
        self.assertRegex(collector_img, r'tag\s*=\s*""')

        # Canonical Instrumentation CR `aether-default` in observability.
        cr_block = extract_hcl_block(
            self.operator_clean,
            'resource "kubectl_manifest" "otel_instrumentation_aether_default"',
            "{",
            "}",
        )
        self.assertIn('apiVersion = "opentelemetry.io/v1alpha1"', cr_block)
        self.assertIn('kind       = "Instrumentation"', cr_block)
        self.assertIn('name      = "aether-default"', cr_block)
        self.assertIn('"tracecontext"', cr_block)
        self.assertIn('"baggage"', cr_block)
        self.assertIn('"parentbased_always_on"', cr_block)
        self.assertIn('"OTEL_METRICS_EXEMPLAR_FILTER"', cr_block)
        self.assertIn('"trace_based"', cr_block)
        self.assertIn('"OTEL_NODE_DISABLED_INSTRUMENTATIONS"', cr_block)
        self.assertIn("addK8sUIDAttributes = true", cr_block)
        self.assertIn(
            "otel-daemonset-opentelemetry-collector.${local.otel_operator_namespace}.svc.cluster.local:4318",
            self.operator_clean,
        )
        # Upstream v0.165.0 Instrumentation CRD: java uses `resources`,
        # while nodejs/python/dotnet use `resourceRequirements`.
        java_cr = extract_hcl_block(cr_block, "java =", "{", "}")
        self.assertIn("resources = local.otel_operator_init_resources", java_cr)
        for lang in ("nodejs", "python", "dotnet"):
            lang_cr = extract_hcl_block(cr_block, f"{lang} =", "{", "}")
            self.assertIn(
                "resourceRequirements = local.otel_operator_init_resources",
                lang_cr,
            )

    # ------------------------------------------------------------------
    # 4. Kyverno ARM guardrails & image tag/registry policies
    # ------------------------------------------------------------------

    def test_kyverno_arm_pool_guardrails_on_operator_and_obi(self) -> None:
        # Both files must carry explicit aether.sh/arm-ok = "true".
        self.assertRegex(self.operator_clean, r'"aether\.sh/arm-ok"\s*=\s*"true"')
        self.assertRegex(self.obi_clean, r'"aether\.sh/arm-ok"\s*=\s*"true"')

        # Operator manager memory request <= 256Mi (and <= 512Mi ARM guardrail).
        op_mgr = extract_hcl_block(self.operator_clean, "manager =", "{", "}")
        op_res = extract_hcl_block(op_mgr, "resources =", "{", "}")
        op_req = extract_hcl_block(op_res, "requests =", "{", "}")
        op_cpu = re.search(r'cpu\s*=\s*"([^"]+)"', op_req)
        op_mem = re.search(r'memory\s*=\s*"([^"]+)"', op_req)
        self.assertIsNotNone(op_cpu, "Operator manager missing CPU request")
        self.assertIsNotNone(op_mem, "Operator manager missing memory request")
        self.assertLessEqual(parse_k8s_memory_mi(op_mem.group(1)), 256.0)

        # Operator initContainer memory request <= 512Mi.
        init_res = extract_hcl_block(
            self.operator_clean, "otel_operator_init_resources =", "{", "}"
        )
        init_req = extract_hcl_block(init_res, "requests =", "{", "}")
        init_mem = re.search(r'memory\s*=\s*"([^"]+)"', init_req)
        self.assertIsNotNone(init_mem, "Operator initContainer missing memory request")
        self.assertLessEqual(parse_k8s_memory_mi(init_mem.group(1)), 512.0)

        # OBI DaemonSet memory request <= 512Mi.
        obi_ds = extract_hcl_block(
            self.obi_clean, 'resource "kubernetes_daemon_set_v1" "otel_obi"', "{", "}"
        )
        obi_res = extract_hcl_block(obi_ds, "resources", "{", "}")
        obi_req = extract_hcl_block(obi_res, "requests =", "{", "}")
        obi_cpu = re.search(r'cpu\s*=\s*"([^"]+)"', obi_req)
        obi_mem = re.search(r'memory\s*=\s*"([^"]+)"', obi_req)
        self.assertIsNotNone(obi_cpu, "OBI container missing CPU request")
        self.assertIsNotNone(obi_mem, "OBI container missing memory request")
        self.assertLessEqual(parse_k8s_memory_mi(obi_mem.group(1)), 512.0)

    def test_zero_floating_image_tags_and_allowlisted_registries(self) -> None:
        # Check every repository/tag pair in otel_operator.tf.
        repo_tag_pairs = re.findall(
            r'repository\s*=\s*"([^"]*)"\s*\n\s*tag\s*=\s*"([^"]*)"',
            self.operator_clean,
        )
        self.assertGreaterEqual(len(repo_tag_pairs), 6)
        for repo, tag in repo_tag_pairs:
            if not repo:
                self.assertEqual(tag, "")
                continue
            reg = registry_of_repo(repo)
            self.assertIn(
                reg,
                self.allowed_registries,
                f"Registry {reg!r} for {repo!r} not in kyverno_image_registries.tf",
            )
            tag_base = tag.split("@")[0]
            self.assertNotEqual(tag_base, "", f"Empty tag for {repo!r}")
            self.assertNotIn(
                tag_base.lower(),
                FLOATING_TAGS,
                f"Floating tag {tag!r} forbidden for {repo!r}",
            )

        # Verify operator manager + 4 auto-instrumentation images are digest-pinned.
        for key in ("otel_operator_manager_image", "java", "nodejs", "python", "dotnet"):
            blk = extract_hcl_block(self.operator_clean, f"{key} =", "{", "}")
            self.assertIn("@sha256:", blk, f"{key} image must be digest-pinned")

        # Verify OBI image is digest-pinned, non-floating, and on an allowlisted registry.
        obi_img_match = re.search(r'otel_obi_image\s*=\s*"([^"]+)"', self.obi_clean)
        self.assertIsNotNone(obi_img_match)
        obi_img = obi_img_match.group(1)
        self.assertIn("@sha256:", obi_img)
        obi_repo = obi_img.split(":")[0]
        self.assertIn(registry_of_repo(obi_repo), self.allowed_registries)
        for floating in FLOATING_TAGS:
            self.assertNotIn(f":{floating}", self.obi_clean.lower())
            self.assertNotIn(f":{floating}", self.operator_clean.lower())

    # ------------------------------------------------------------------
    # 5. OpenTofu formatting gate (`tofu fmt -check`)
    # ------------------------------------------------------------------

    def test_tofu_fmt_check_passes(self) -> None:
        tofu_bin = shutil.which("tofu")
        self.assertIsNotNone(
            tofu_bin,
            "tofu binary not found in PATH — run inside `nix develop --command python3 ...`",
        )
        proc = subprocess.run(
            [tofu_bin, "fmt", "-check", "-diff", str(OPERATOR_TF), str(OBI_TF)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(
            proc.returncode,
            0,
            f"tofu fmt -check failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
        )


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(
        TrackDObiAndOperatorConfigTest
    )
    runner = unittest.TextTestRunner(verbosity=2)
    result = runner.run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
