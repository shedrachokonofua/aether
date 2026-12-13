#!/usr/bin/env python3
"""Offline validation for ClickHouse profile/entity SQL and Nix OTel collector configs.

Exercises:
1. Static SQL & Nix invariants (no raw private profile stack/attribute columns in
   otel.profile_* views, DEFINER = aether + SQL SECURITY DEFINER, 44-k8s-entity-history.sql
   registration and grafana_readonly grants in clickhouse.nix).
2. Live offline ClickHouse 26.8 execution (via clickhouse local in Docker) of
   43-otel-profiles.sql and 44-k8s-entity-history.sql against synthetic fixtures
   covering Kata hypervisor host processes, unmatched containers, pods, host
   processes, pprof, 1m SummingMergeTree rollups, sparse entity_delete events,
   and post-deletion IP-reuse as-of lookups.
3. Nix evaluation of collector.nix, clickhouse.nix, and otel-agent.nix plus
   real otelcol-contrib 0.167.0 config validation (`validate`) on every rendered
   YAML (central, profiles-ingress, and host otel-agent).
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import socket
import subprocess
import time
import unittest
import urllib.request
import yaml


REPO_ROOT = Path(__file__).resolve().parents[1]
SQL_DIR = REPO_ROOT / "ansible/playbooks/monitoring_stack/clickhouse"
PROFILES_SQL_PATH = SQL_DIR / "43-otel-profiles.sql"
ENTITY_SQL_PATH = SQL_DIR / "44-k8s-entity-history.sql"
OTEL_SCHEMA_SQL_PATH = SQL_DIR / "20-otel-schema.sql"
CLICKHOUSE_NIX_PATH = REPO_ROOT / "nix/hosts/monitoring-stack/clickhouse.nix"
COLLECTOR_NIX_PATH = REPO_ROOT / "nix/hosts/monitoring-stack/collector.nix"
OTEL_AGENT_NIX_PATH = REPO_ROOT / "nix/modules/otel-agent.nix"

CLICKHOUSE_IMAGE = (
    "clickhouse/clickhouse-server"
    "@sha256:b183a9a48a572846da889d789c63645de57a3ee78b3bc2df72c723a42e2d3227"
)
OTEL_CONTRIB_IMAGE = "otel/opentelemetry-collector-contrib:0.167.0"

FORBIDDEN_PROFILE_COLUMNS = {
    "FunctionNames",
    "FileNames",
    "Addresses",
    "LineNumbers",
    "MappingFileNames",
    "ProfileAttributes",
    "SampleAttributes",
    "function_names",
    "file_names",
    "addresses",
    "line_numbers",
    "mapping_file_names",
    "profile_attributes",
    "sample_attributes",
}

EXPECTED_CENSUS_COLUMNS = [
    "bucket",
    "node",
    "cluster",
    "k8s_namespace",
    "k8s_pod_uid",
    "container_id",
    "profile_scope",
    "sample_count",
    "profile_rows",
    "trace_linked_rows",
    "span_linked_rows",
    "exact_linked_rows",
]

EXPECTED_WORKLOAD_LEGACY_COLUMNS = [
    "bucket",
    "node",
    "cluster",
    "k8s_namespace",
    "workload",
    "container",
    "service_name",
    "service_namespace",
    "deployment_environment",
    "sample_source",
    "sample_count",
    "profile_rows",
    "trace_linked_rows",
    "span_linked_rows",
    "estimated_cpu_ns",
    "estimated_cpu_seconds",
]


def _docker_image_available(image: str) -> bool:
    try:
        res = subprocess.run(
            ["docker", "image", "inspect", image],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=10,
        )
        return res.returncode == 0
    except (FileNotFoundError, subprocess.SubprocessError):
        return False


def _sanitize_for_clickhouse_local(sql: str) -> str:
    """Adapt production DDL for single-user clickhouse local sandbox execution.

    clickhouse local has neither the custom `telemetry` storage policy nor the
    `aether` user account. Production invariants (storage_policy, DEFINER,
    SQL SECURITY DEFINER) are asserted on the raw SQL files separately.
    """
    out = re.sub(r",\s*storage_policy\s*=\s*'telemetry'", "", sql)
    out = re.sub(r"\bDEFINER\s*=\s*aether\s+SQL\s+SECURITY\s+DEFINER\b", "", out)
    return out


def run_clickhouse_local(sql: str) -> list[dict]:
    run = subprocess.run(
        [
            "docker",
            "run",
            "--rm",
            "-i",
            "--pull=never",
            "--network=none",
            "--entrypoint",
            "clickhouse",
            CLICKHOUSE_IMAGE,
            "local",
            "--multiquery",
        ],
        input=sql,
        text=True,
        capture_output=True,
        timeout=60,
    )
    if run.returncode != 0:
        raise AssertionError(f"clickhouse local failed ({run.returncode}):\n{run.stderr}")
    rows = []
    for line in run.stdout.splitlines():
        line = line.strip()
        if line:
            rows.append(json.loads(line))
    return rows


def eval_nix_configs() -> dict[str, str]:
    expr = f"""
let
  flake = builtins.getFlake (toString {REPO_ROOT});
  pkgs = flake.inputs.nixpkgs.legacyPackages.${{builtins.currentSystem}};
  lib = pkgs.lib;
  facts = (import {REPO_ROOT}/nix/lib/facts.nix {{ inherit pkgs; }}).facts;

  evalCollector = lib.evalModules {{
    modules = [
      ({{ lib, ... }}: {{
        options = {{
          networking.hostName = lib.mkOption {{ type = lib.types.str; default = "monitoring-stack"; }};
          networking.firewall.allowedTCPPorts = lib.mkOption {{ type = lib.types.listOf lib.types.port; default = []; }};
          assertions = lib.mkOption {{ type = lib.types.listOf lib.types.anything; default = []; }};
          aether.openbao-agent.templates = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          aether.step-ca-cert.onRenew = lib.mkOption {{ type = lib.types.listOf lib.types.str; default = []; }};
          systemd.tmpfiles.rules = lib.mkOption {{ type = lib.types.listOf lib.types.str; default = []; }};
          systemd.services = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          virtualisation.quadlet.containers = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          environment.etc = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
        }};
      }})
      {COLLECTOR_NIX_PATH}
    ];
    specialArgs = {{ inherit pkgs facts; }};
  }};

  evalAgent = extraCfg: lib.evalModules {{
    modules = [
      ({{ lib, ... }}: {{
        options = {{
          networking.hostName = lib.mkOption {{ type = lib.types.str; default = "home-gateway-stack"; }};
          system.nixos.version = lib.mkOption {{ type = lib.types.str; default = "26.11"; }};
          system.nixos.label = lib.mkOption {{ type = lib.types.str; default = "test"; }};
          system.nixos.revision = lib.mkOption {{ type = lib.types.str; default = "deadbeef"; }};
          boot.kernelPackages.kernel.version = lib.mkOption {{ type = lib.types.str; default = "6.18.0"; }};
          services.cloud-init.enable = lib.mkOption {{ type = lib.types.bool; default = false; }};
          services.opentelemetry-collector = {{
            enable = lib.mkOption {{ type = lib.types.bool; default = false; }};
            package = lib.mkOption {{ type = lib.types.package; default = pkgs.hello; }};
            settings = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
            validateConfigFile = lib.mkOption {{ type = lib.types.bool; default = true; }};
          }};
          systemd.services = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
        }};
      }})
      {OTEL_AGENT_NIX_PATH}
      extraCfg
    ];
    specialArgs = {{ inherit pkgs; }};
  }};

  agentHome = evalAgent {{
    networking.hostName = "home-gateway-stack";
    aether.otel-agent = {{
      enable = true;
      journald.flattenEntries = true;
      prometheusScrapeConfigs = [
        {{ job_name = "caddy"; targets = [ "localhost:2019" ]; }}
      ];
    }};
  }};

  agentMonitoring = evalAgent {{
    networking.hostName = "monitoring-stack";
    aether.otel-agent = {{
      enable = true;
      otlpReceiver.enable = false;
      selfTelemetryOtlp = true;
      runAsRoot = true;
      featureGates = [ "filelog.allowFileDeletion" ];
      extraLogPipelines.qss_observations = {{
        receiver = {{
          include = [ "/var/lib/qss-exporter/observations/*.ndjson" ];
          start_at = "beginning";
          delete_after_read = true;
        }};
        storage = {{
          directory = "/var/lib/qss-exporter/otel-storage";
          create_directory = true;
        }};
        resourceAttributes = {{ "log.source" = "qss_observations"; }};
      }};
    }};
  }};

  evalClickhouse = lib.evalModules {{
    modules = [
      ({{ lib, ... }}: {{
        options = {{
          aether.monitoring-stack.rehearsal = lib.mkOption {{ type = lib.types.bool; default = false; }};
          aether.openbao-agent = {{
            enable = lib.mkOption {{ type = lib.types.bool; default = false; }};
            templates = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          }};
          systemd.tmpfiles.rules = lib.mkOption {{ type = lib.types.listOf lib.types.str; default = []; }};
          systemd.services = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          virtualisation.quadlet.containers = lib.mkOption {{ type = lib.types.attrsOf lib.types.anything; default = {{}}; }};
          environment.systemPackages = lib.mkOption {{ type = lib.types.listOf lib.types.package; default = []; }};
        }};
      }})
      {CLICKHOUSE_NIX_PATH}
    ];
    specialArgs = {{ inherit pkgs facts; }};
  }};

  yamlFmt = pkgs.formats.yaml {{ }};
in {{
  central_yaml = builtins.readFile evalCollector.config.environment.etc."otel-central/config.yaml".source;
  profiles_ingress_yaml = builtins.readFile evalCollector.config.environment.etc."otel-profiles-ingress/config.yaml".source;
  agent_home_yaml = builtins.readFile (yamlFmt.generate "agent-home.yaml" agentHome.config.services.opentelemetry-collector.settings);
  agent_monitoring_yaml = builtins.readFile (yamlFmt.generate "agent-mon.yaml" agentMonitoring.config.services.opentelemetry-collector.settings);
  clickhouse_access_sql = evalClickhouse.config.aether.openbao-agent.templates."clickhouse-access.sql".contents;
}}
"""
    res = subprocess.run(
        ["nix", "eval", "--impure", "--json", "--expr", expr],
        text=True,
        capture_output=True,
        timeout=120,
    )
    if res.returncode != 0:
        raise AssertionError(f"nix eval failed ({res.returncode}):\n{res.stderr}")
    return json.loads(res.stdout)


def validate_otel_yaml(yaml_text: str, extra_args: list[str] | None = None, env: dict[str, str] | None = None) -> None:
    cmd = ["docker", "run", "--rm", "-i", "--pull=never", "--network=none"]
    for k, v in (env or {}).items():
        cmd.extend(["-e", f"{k}={v}"])
    cmd.extend([OTEL_CONTRIB_IMAGE, "validate", "--config=file:/dev/stdin"])
    if extra_args:
        cmd.extend(extra_args)
    res = subprocess.run(cmd, input=yaml_text, text=True, capture_output=True, timeout=60)
    if res.returncode != 0:
        raise AssertionError(
            f"otelcol-contrib validate failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )


def parse_create_views(sql: str) -> dict[str, str]:
    """Return mapping of view_name -> full CREATE OR REPLACE VIEW statement."""
    views: dict[str, str] = {}
    pattern = re.compile(
        r"(CREATE\s+OR\s+REPLACE\s+VIEW\s+([a-zA-Z0-9_.]+)\b.*?;)",
        re.IGNORECASE | re.DOTALL,
    )
    for match in pattern.finditer(sql):
        views[match.group(2)] = match.group(1)
    return views


class StaticSqlAndRegistrationTests(unittest.TestCase):
    def test_profile_views_security_definer_and_no_raw_stack_projection(self):
        sql = PROFILES_SQL_PATH.read_text(encoding="utf-8")
        views = parse_create_views(sql)
        self.assertIn("otel.profile_cpu_by_workload", views)
        self.assertIn("otel.profile_coverage_census_minute", views)
        self.assertIn("otel.profile_kubelet_cpu", views)
        self.assertIn("otel.profile_kubelet_paths", views)

        for name, stmt in views.items():
            if not name.startswith("otel.profile_"):
                continue
            with self.subTest(view=name):
                self.assertRegex(stmt, r"\bDEFINER\s*=\s*aether\b")
                self.assertRegex(stmt, r"\bSQL\s+SECURITY\s+DEFINER\b")
                # Check that none of the forbidden raw columns are projected as output aliases
                # or bare select items (kubelet views only inspect FunctionNames inside
                # multiIf/arrayExists to map to fixed category strings).
                select_body = stmt.split("SELECT", 1)[1].rsplit("FROM", 1)[0]
                for col in FORBIDDEN_PROFILE_COLUMNS:
                    self.assertNotRegex(
                        select_body,
                        rf"\bAS\s+`?{re.escape(col)}`?\b",
                        f"View {name} must not project raw column {col}",
                    )
                    if name in ("otel.profile_cpu_by_workload", "otel.profile_coverage_census_minute"):
                        self.assertNotIn(
                            col,
                            select_body,
                            f"View {name} must not reference raw column {col} in SELECT",
                        )

    def test_profile_rollup_table_and_mv_present(self):
        sql = PROFILES_SQL_PATH.read_text(encoding="utf-8")
        self.assertIn("CREATE TABLE IF NOT EXISTS otel_private.otel_profile_cpu_by_workload_1m", sql)
        self.assertIn("SummingMergeTree", sql)
        self.assertIn("INTERVAL 14 DAY", sql)
        self.assertIn("CREATE MATERIALIZED VIEW otel_private.otel_profile_cpu_by_workload_1m_mv", sql)
        self.assertRegex(
            sql,
            r"CREATE\s+MATERIALIZED\s+VIEW\s+otel_private\.otel_profile_cpu_by_workload_1m_mv\s+"
            r"TO\s+otel_private\.otel_profile_cpu_by_workload_1m\s+"
            r"DEFINER\s*=\s*aether\s+SQL\s+SECURITY\s+DEFINER",
        )
        for proc in ("cloud-hypervisor", "containerd-shim-kata-v2", "virtiofsd"):
            self.assertIn(proc, sql)

    def test_entity_history_sql_and_clickhouse_nix_registration(self):
        entity_sql = ENTITY_SQL_PATH.read_text(encoding="utf-8")
        views = parse_create_views(entity_sql)
        self.assertIn("otel.k8s_entity_intervals", views)
        self.assertRegex(views["otel.k8s_entity_intervals"], r"\bDEFINER\s*=\s*aether\b")
        self.assertRegex(views["otel.k8s_entity_intervals"], r"\bSQL\s+SECURITY\s+DEFINER\b")
        self.assertIn("CREATE TABLE IF NOT EXISTS otel.k8s_entity_events", entity_sql)
        self.assertIn("CREATE TABLE IF NOT EXISTS otel.k8s_entity_intervals_state", entity_sql)
        self.assertIn("AggregatingMergeTree", entity_sql)
        self.assertIn("INTERVAL 30 DAY", entity_sql)

        ch_nix = CLICKHOUSE_NIX_PATH.read_text(encoding="utf-8")
        self.assertIn("44-k8s-entity-history.sql", ch_nix)
        self.assertIn("GRANT SELECT ON otel.k8s_entity_intervals TO grafana_readonly_role;", ch_nix)
        self.assertIn("GRANT INSERT ON otel_private.otel_profile_cpu_by_workload_1m TO otel_profiles_writer_role;", ch_nix)


@unittest.skipUnless(_docker_image_available(CLICKHOUSE_IMAGE), "ClickHouse Docker image not available locally")
class ClickHouseLocalExecutionTests(unittest.TestCase):
    def test_profiles_views_and_1m_rollup_behavior(self):
        ddl = _sanitize_for_clickhouse_local(PROFILES_SQL_PATH.read_text(encoding="utf-8"))
        fixture = """
INSERT INTO otel_private.otel_profiles
(Timestamp, ProfileId, SampleType, SampleUnit, ServiceName, ResourceAttributes, ScopeName, ScopeVersion,
 ProfileAttributes, SampleAttributes, StackHash, Addresses, FunctionNames, FileNames, LineNumbers,
 MappingFileNames, Values, TimestampsUnixNano, DurationNano, Period, PeriodType, PeriodUnit, TraceId, SpanId)
VALUES
-- 1. Regular matched pod, exact trace + span link (3 samples)
('2026-12-13 05:10:05.000000000', 'p1', 'samples', 'count', 'lute-core',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-neo','k8s.namespace.name':'siren',
  'k8s.deployment.name':'lute','k8s.pod.uid':'uid-lute-1','k8s.container.name':'lute',
  'container.id':'containerd://abcdef0123456789','service.namespace':'lute',
  'deployment.environment.name':'home','aether.profile.scope':'pod'},
 'ebpf', '0.167.0', {'secret':'private'}, {'k':'v'}, 1, [1], ['secret_fn'], ['secret.rs'], [10], ['/bin/lute'],
 [], [100, 200, 300], 15000000000, 52631578, 'cpu', 'nanoseconds',
 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', '1111111111111111'),
-- 2. Regular matched pod, trace-only link (2 samples)
('2026-12-13 05:10:15.000000000', 'p2', 'samples', 'count', 'lute-core',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-neo','k8s.namespace.name':'siren',
  'k8s.deployment.name':'lute','k8s.pod.uid':'uid-lute-1','k8s.container.name':'lute',
  'container.id':'abcdef0123456789','service.namespace':'lute',
  'deployment.environment.name':'home','aether.profile.scope':'pod'},
 'ebpf', '0.167.0', {}, {}, 2, [2], ['fn2'], ['f2.rs'], [20], ['/bin/lute'],
 [], [400, 500], 15000000000, 52631578, 'cpu', 'nanoseconds',
 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', '0000000000000000'),
-- 3. Kata hypervisor host processes (cloud-hypervisor, containerd-shim-kata-v2, virtiofsd)
('2026-12-13 05:10:20.000000000', 'p3', 'samples', 'count', '',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-smith',
  'process.executable.name':'cloud-hypervisor','k8s.namespace.name':'sandbox-leak-guard',
  'k8s.pod.uid':'should-not-leak','container.id':'should-not-leak'},
 'ebpf', '0.167.0', {}, {}, 3, [3], ['kvm_run'], ['kvm.c'], [1], ['/usr/bin/cloud-hypervisor'],
 [], [100, 200, 300, 400], 15000000000, 52631578, 'cpu', 'nanoseconds', '', ''),
('2026-12-13 05:10:22.000000000', 'p4', 'samples', 'count', '',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-smith',
  'process.executable.name':'containerd-shim-kata-v2'},
 'ebpf', '0.167.0', {}, {}, 4, [4], ['shim'], ['shim.go'], [1], ['/usr/bin/containerd-shim-kata-v2'],
 [], [100, 200], 15000000000, 52631578, 'cpu', 'nanoseconds', '', ''),
('2026-12-13 05:10:24.000000000', 'p5', 'samples', 'count', '',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-smith',
  'process.executable.name':'virtiofsd'},
 'ebpf', '0.167.0', {}, {}, 5, [5], ['fs'], ['fs.rs'], [1], ['/usr/bin/virtiofsd'],
 [], [100], 15000000000, 52631578, 'cpu', 'nanoseconds', '', ''),
-- 4. Unmatched container (container.id present, no pod UID)
('2026-12-13 05:10:30.000000000', 'p6', 'samples', 'count', '',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-neo',
  'container.id':'deadbeef9999','aether.profile.scope':'unmatched_container'},
 'ebpf', '0.167.0', {}, {}, 6, [6], ['fn'], ['f'], [1], ['/bin/x'],
 [], [100, 200], 15000000000, 52631578, 'cpu', 'nanoseconds', '', ''),
-- 5. Host process (kubelet)
('2026-12-13 05:10:35.000000000', 'p7', 'samples', 'count', '',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-mouse',
  'process.executable.name':'kubelet','aether.profile.scope':'host'},
 'ebpf', '0.167.0', {}, {}, 7, [7], ['cadvisor/manager.(*containerData).housekeeping'], ['m.go'], [1], ['/bin/kubelet'],
 [], [100, 200, 300], 15000000000, 52631578, 'cpu', 'nanoseconds', '', ''),
-- 6. pprof CPU profile
('2026-12-13 05:10:40.000000000', 'p8', 'cpu', 'nanoseconds', 'kubelet',
 {'k8s.cluster.name':'aether-k8s','k8s.node.name':'talos-mouse'},
 'pprof', '0.167.0', {}, {}, 8, [8], ['fn'], ['f'], [1], ['/bin/kubelet'],
 [10000000, 20000000], [], 60000000000, 10000000, 'cpu', 'nanoseconds', '', '');
"""
        # 1. Verify schema of every otel.profile_* view via DESCRIBE TABLE
        for view in (
            "otel.profile_cpu_by_workload",
            "otel.profile_coverage_census_minute",
            "otel.profile_kubelet_cpu",
            "otel.profile_kubelet_paths",
        ):
            cols = run_clickhouse_local(ddl + f"DESCRIBE TABLE {view} FORMAT JSONEachRow;")
            col_names = [c["name"] for c in cols]
            for forbidden in FORBIDDEN_PROFILE_COLUMNS:
                self.assertNotIn(forbidden, col_names, f"{view} leaked column {forbidden}")
            if view == "otel.profile_coverage_census_minute":
                self.assertEqual(col_names, EXPECTED_CENSUS_COLUMNS)
            if view == "otel.profile_cpu_by_workload":
                for legacy_col in EXPECTED_WORKLOAD_LEGACY_COLUMNS:
                    self.assertIn(legacy_col, col_names)
                self.assertIn("profile_scope", col_names)

        # 2. Verify otel.profile_cpu_by_workload classification
        wl_rows = run_clickhouse_local(
            ddl
            + fixture
            + "SELECT node, k8s_namespace, workload, sample_source, profile_scope, sample_count, "
            + "profile_rows, trace_linked_rows, span_linked_rows, estimated_cpu_ns "
            + "FROM otel.profile_cpu_by_workload ORDER BY node, profile_scope, workload, sample_source FORMAT JSONEachRow;"
        )
        by_key = {(r["node"], r["profile_scope"], r["workload"], r["sample_source"]): r for r in wl_rows}
        self.assertIn(("talos-neo", "pod", "lute", "ebpf"), by_key)
        lute = by_key[("talos-neo", "pod", "lute", "ebpf")]
        self.assertEqual(lute["k8s_namespace"], "siren")
        self.assertEqual(int(lute["sample_count"]), 5)
        self.assertEqual(int(lute["trace_linked_rows"]), 2)
        self.assertEqual(int(lute["span_linked_rows"]), 1)

        # Kata hypervisor processes are strictly isolated as kata_hypervisor with blank k8s_namespace
        for proc, expected_samples in (
            ("cloud-hypervisor", 4),
            ("containerd-shim-kata-v2", 2),
            ("virtiofsd", 1),
        ):
            key = ("talos-smith", "kata_hypervisor", f"kata-hypervisor/{proc}", "ebpf")
            self.assertIn(key, by_key, f"Missing kata hypervisor row for {proc}")
            self.assertEqual(by_key[key]["k8s_namespace"], "")
            self.assertEqual(int(by_key[key]["sample_count"]), expected_samples)

        self.assertIn(("talos-neo", "unmatched_container", "unmatched_container", "ebpf"), by_key)
        self.assertIn(("talos-mouse", "host", "host", "ebpf"), by_key)
        self.assertIn(("talos-mouse", "host", "kubelet", "pprof"), by_key)
        self.assertEqual(int(by_key[("talos-mouse", "host", "kubelet", "pprof")]["estimated_cpu_ns"]), 30000000)

        # 3. Verify otel.profile_coverage_census_minute
        census_rows = run_clickhouse_local(
            ddl
            + fixture
            + "SELECT node, k8s_namespace, k8s_pod_uid, container_id, profile_scope, "
            + "sample_count, profile_rows, trace_linked_rows, span_linked_rows, exact_linked_rows "
            + "FROM otel.profile_coverage_census_minute ORDER BY profile_scope, node FORMAT JSONEachRow;"
        )
        pod_census = [r for r in census_rows if r["profile_scope"] == "pod"]
        self.assertEqual(len(pod_census), 1)
        self.assertEqual(pod_census[0]["k8s_pod_uid"], "uid-lute-1")
        self.assertEqual(pod_census[0]["container_id"], "abcdef0123456789")  # containerd:// stripped
        self.assertEqual(int(pod_census[0]["sample_count"]), 5)
        self.assertEqual(int(pod_census[0]["trace_linked_rows"]), 2)
        self.assertEqual(int(pod_census[0]["span_linked_rows"]), 1)
        self.assertEqual(int(pod_census[0]["exact_linked_rows"]), 1)

        kata_census = [r for r in census_rows if r["profile_scope"] == "kata_hypervisor"]
        self.assertEqual(len(kata_census), 1)
        self.assertEqual(kata_census[0]["k8s_namespace"], "")
        self.assertEqual(kata_census[0]["k8s_pod_uid"], "")
        self.assertEqual(kata_census[0]["container_id"], "")
        self.assertEqual(int(kata_census[0]["sample_count"]), 7)

        # 4. Verify 1-minute SummingMergeTree MV populated automatically on INSERT
        mv_rows = run_clickhouse_local(
            ddl
            + fixture
            + "SELECT node, profile_scope, workload, sample_source, "
            + "sum(sample_count) AS sample_count, sum(exact_linked_rows) AS exact_linked_rows, "
            + "sum(estimated_cpu_ns) AS estimated_cpu_ns "
            + "FROM otel_private.otel_profile_cpu_by_workload_1m "
            + "GROUP BY node, profile_scope, workload, sample_source "
            + "ORDER BY node, profile_scope, workload, sample_source FORMAT JSONEachRow;"
        )
        mv_by_key = {(r["node"], r["profile_scope"], r["workload"], r["sample_source"]): r for r in mv_rows}
        self.assertEqual(set(mv_by_key.keys()), set(by_key.keys()))
        self.assertEqual(int(mv_by_key[("talos-neo", "pod", "lute", "ebpf")]["exact_linked_rows"]), 1)
        self.assertEqual(int(mv_by_key[("talos-neo", "pod", "lute", "ebpf")]["sample_count"]), 5)

    def test_k8s_entity_history_deletion_and_ip_reuse(self):
        schema_ddl = _sanitize_for_clickhouse_local(OTEL_SCHEMA_SQL_PATH.read_text(encoding="utf-8"))
        entity_ddl = _sanitize_for_clickhouse_local(ENTITY_SQL_PATH.read_text(encoding="utf-8"))
        fixture = """
INSERT INTO otel.otel_logs
(Timestamp, TraceId, SpanId, TraceFlags, SeverityText, SeverityNumber, ServiceName, Body,
 ResourceSchemaUrl, ResourceAttributes, ScopeSchemaUrl, ScopeName, ScopeVersion, ScopeAttributes,
 LogAttributes, EventName)
VALUES
-- Pod A created/observed at 05:00:00 with IP 10.244.1.10 (nested JSON entity format)
('2026-12-13 05:00:00.000000000', '', '', 0, 'INFO', 9, 'k8s-cluster', '', '',
 {'k8s.cluster.name':'aether-k8s'}, '', 'k8sclusterreceiver', '0.167.0', {'otel.entity.event_as_log':'true'},
 {'otel.entity.type':'k8s.pod',
  'otel.entity.event.type':'entity_state',
  'otel.entity.id':'{"k8s.pod.uid":"pod-uid-A"}',
  'otel.entity.attributes':'{"k8s.namespace.name":"siren","k8s.node.name":"talos-neo","k8s.pod.name":"lute-old-1","k8s.pod.ip":"10.244.1.10","k8s.deployment.name":"lute","container.id":"containerd://aaaa1111","container.image.name":"registry/lute","container.image.tag":"v1"}'},
 'entity_state'),
-- Pod A periodic state at 05:05:00
('2026-12-13 05:05:00.000000000', '', '', 0, 'INFO', 9, 'k8s-cluster', '', '',
 {'k8s.cluster.name':'aether-k8s'}, '', 'k8sclusterreceiver', '0.167.0', {'otel.entity.event_as_log':'true'},
 {'otel.entity.type':'k8s.pod',
  'otel.entity.event.type':'entity_state',
  'otel.entity.id':'{"k8s.pod.uid":"pod-uid-A"}',
  'otel.entity.attributes':'{"k8s.namespace.name":"siren","k8s.node.name":"talos-neo","k8s.pod.name":"lute-old-1","k8s.pod.ip":"10.244.1.10","k8s.deployment.name":"lute"}'},
 'entity_state'),
-- Pod A deleted at 05:07:00 with SPARSE payload (only entity.id and entity.type)
('2026-12-13 05:07:00.000000000', '', '', 0, 'INFO', 9, 'k8s-cluster', '', '',
 {'k8s.cluster.name':'aether-k8s'}, '', 'k8sclusterreceiver', '0.167.0', {'otel.entity.event_as_log':'true'},
 {'otel.entity.type':'k8s.pod',
  'otel.entity.event.type':'entity_delete',
  'otel.entity.id':'{"k8s.pod.uid":"pod-uid-A"}'},
 'entity_delete'),
-- Pod B created at 05:08:00 REUSING IP 10.244.1.10 (flat attribute format)
('2026-12-13 05:08:00.000000000', '', '', 0, 'INFO', 9, 'k8s-cluster', '', '',
 {'k8s.cluster.name':'aether-k8s','k8s.namespace.name':'pop','k8s.node.name':'talos-neo'}, '',
 'k8sclusterreceiver', '0.167.0', {'otel.entity.event_as_log':'true'},
 {'otel.entity.type':'k8s.pod',
  'otel.entity.event.type':'entity_state',
  'otel.entity.id':'pod-uid-B',
  'k8s.pod.uid':'pod-uid-B',
  'k8s.pod.name':'pop-api-2',
  'k8s.pod.ip':'10.244.1.10',
  'k8s.statefulset.name':'pop-api',
  'container.id':'cri-o://bbbb2222',
  'container.image.name':'registry/pop',
  'container.image.tag':'v2'},
 'entity_state'),
-- Non-entity log must be ignored
('2026-12-13 05:09:00.000000000', '', '', 0, 'INFO', 9, 'lute-core', 'ordinary log', '',
 {}, '', 'app', '1.0', {}, {}, '');
"""
        # As-of lookup at 05:03:00 must return ONLY Pod A with preserved metadata & deleted_at
        rows_at_a = run_clickhouse_local(
            schema_ddl
            + entity_ddl
            + fixture
            + """
SELECT entity_id, entity_type, event_type, k8s_namespace, k8s_node, k8s_pod_uid, k8s_pod_name,
       k8s_pod_ip, owner_kind, owner_name, container_id, image_name, image_tag,
       toString(first_seen) AS first_seen_str, toString(last_seen) AS last_seen_str,
       deleted_at IS NOT NULL AS is_deleted
FROM otel.k8s_entity_intervals
WHERE entity_type = 'k8s.pod'
  AND k8s_pod_ip = '10.244.1.10'
  AND first_seen <= toDateTime64('2026-12-13 05:03:00', 9)
  AND (deleted_at IS NULL OR deleted_at >= toDateTime64('2026-12-13 05:03:00', 9))
FORMAT JSONEachRow;
"""
        )
        self.assertEqual(len(rows_at_a), 1)
        pod_a = rows_at_a[0]
        self.assertEqual(pod_a["entity_id"], "pod-uid-A")
        self.assertEqual(pod_a["event_type"], "entity_delete")
        self.assertEqual(pod_a["k8s_namespace"], "siren")
        self.assertEqual(pod_a["k8s_pod_name"], "lute-old-1")
        self.assertEqual(pod_a["k8s_pod_ip"], "10.244.1.10")
        self.assertEqual(pod_a["owner_kind"], "Deployment")
        self.assertEqual(pod_a["owner_name"], "lute")
        self.assertEqual(pod_a["container_id"], "aaaa1111")
        self.assertEqual(pod_a["image_name"], "registry/lute")
        self.assertEqual(pod_a["image_tag"], "v1")
        self.assertEqual(pod_a["is_deleted"], 1)

        # As-of lookup at 05:09:00 must return ONLY Pod B (active, deleted_at IS NULL)
        rows_at_b = run_clickhouse_local(
            schema_ddl
            + entity_ddl
            + fixture
            + """
SELECT entity_id, event_type, k8s_namespace, k8s_pod_name, owner_kind, owner_name,
       container_id, image_name, image_tag, deleted_at IS NULL AS is_active
FROM otel.k8s_entity_intervals
WHERE entity_type = 'k8s.pod'
  AND k8s_pod_ip = '10.244.1.10'
  AND first_seen <= toDateTime64('2026-12-13 05:09:00', 9)
  AND (deleted_at IS NULL OR deleted_at >= toDateTime64('2026-12-13 05:09:00', 9))
FORMAT JSONEachRow;
"""
        )
        self.assertEqual(len(rows_at_b), 1)
        pod_b = rows_at_b[0]
        self.assertEqual(pod_b["entity_id"], "pod-uid-B")
        self.assertEqual(pod_b["event_type"], "entity_state")
        self.assertEqual(pod_b["k8s_namespace"], "pop")
        self.assertEqual(pod_b["owner_kind"], "StatefulSet")
        self.assertEqual(pod_b["owner_name"], "pop-api")
        self.assertEqual(pod_b["container_id"], "bbbb2222")
        self.assertEqual(pod_b["is_active"], 1)


class NixAndCollectorConfigTests(unittest.TestCase):
    rendered: dict[str, str] = {}

    @classmethod
    def setUpClass(cls):
        cls.rendered = eval_nix_configs()

    def test_central_collector_rendered_config(self):
        cfg = yaml.safe_load(self.rendered["central_yaml"])
        procs = cfg["processors"]
        pipelines = cfg["service"]["pipelines"]

        # Trace redaction
        self.assertIn("transform/redact_traces", procs)
        self.assertIn("transform/redact_traces", pipelines["traces"]["processors"])
        redact_stmts = "\n".join(procs["transform/redact_traces"]["trace_statements"][0]["statements"])
        for token in (
            "api_key",
            "x-amz-signature",
            "x-amz-security-token",
            "/executions/webhook/",
            "http.request.header.authorization",
            "http.request.header.cookie",
            "http.request.header.set_cookie",
            "http.request.header.x_api_key",
            "gen_ai.prompt",
            "gen_ai.completion",
            "gen_ai.input.messages",
            "gen_ai.output.messages",
            "gen_ai.tool.call.arguments",
        ):
            self.assertIn(token, redact_stmts)

        # Caddy trace context in central logs pipeline
        self.assertIn("transform/caddy_trace_context", procs)
        self.assertIn("transform/caddy_trace_context", pipelines["logs"]["processors"])

        # Scrape host identity promotion + proxmox per-host labels + profiles ingress scrape
        self.assertIn("transform/scrape_host_identity", procs)
        self.assertIn("transform/scrape_host_identity", pipelines["metrics/scrape"]["processors"])
        scrape_jobs = {j["job_name"]: j for j in cfg["receivers"]["prometheus"]["config"]["scrape_configs"]}
        self.assertIn("otel-profiles-ingress", scrape_jobs)
        self.assertEqual(scrape_jobs["otel-profiles-ingress"]["static_configs"][0]["targets"], ["localhost:8890"])
        expected_hosts = {
            "192.168.2.201": "niobe",
            "192.168.2.202": "trinity",
            "192.168.2.203": "oracle",
            "192.168.2.204": "smith",
            "192.168.2.205": "neo",
        }
        for job_name, port in (("proxmox-hosts-node", "9100"), ("proxmox-hosts-smart", "9633")):
            static_cfgs = scrape_jobs[job_name]["static_configs"]
            seen = {sc["targets"][0]: sc["labels"] for sc in static_cfgs}
            for ip, hostname in expected_hosts.items():
                self.assertIn(f"{ip}:{port}", seen)
                self.assertEqual(seen[f"{ip}:{port}"]["host"], hostname)
                self.assertEqual(seen[f"{ip}:{port}"]["host_name"], hostname)

        # Service graph store TTL raised to 15s
        self.assertEqual(cfg["connectors"]["service_graph"]["store"]["ttl"], "15s")

    def test_profiles_ingress_rendered_config(self):
        cfg = yaml.safe_load(self.rendered["profiles_ingress_yaml"])
        self.assertEqual(cfg["exporters"]["clickhouse"]["sending_queue"]["batch"]["max_size"], 32768)
        telemetry = cfg["service"]["telemetry"]
        self.assertEqual(telemetry["resource"]["host.name"], "monitoring-stack")
        prom_reader = telemetry["metrics"]["readers"][0]["pull"]["exporter"]["prometheus"]
        self.assertEqual(prom_reader["host"], "127.0.0.1")
        self.assertEqual(prom_reader["port"], 8890)

    def test_otel_agent_rendered_configs(self):
        home_cfg = yaml.safe_load(self.rendered["agent_home_yaml"])
        mon_cfg = yaml.safe_load(self.rendered["agent_monitoring_yaml"])

        for name, cfg, expected_host in (
            ("home-gateway-stack", home_cfg, "home-gateway-stack"),
            ("monitoring-stack", mon_cfg, "monitoring-stack"),
        ):
            with self.subTest(host=name):
                ml = cfg["processors"]["memory_limiter"]
                self.assertEqual(ml["check_interval"], "5s")
                self.assertEqual(ml["limit_mib"], 400)
                self.assertEqual(ml["spike_limit_mib"], 100)
                for pname, pipe in cfg["service"]["pipelines"].items():
                    self.assertEqual(pipe["processors"][0], "memory_limiter", f"{name}:{pname}")

                self.assertIn("file_storage/queue", cfg["extensions"])
                self.assertIn("file_storage/queue", cfg["service"]["extensions"])
                exp = cfg["exporters"]["otlphttp"]
                self.assertEqual(exp["compression"], "gzip")
                self.assertTrue(exp["retry_on_failure"]["enabled"])
                self.assertTrue(exp["sending_queue"]["enabled"])
                self.assertEqual(exp["sending_queue"]["storage"], "file_storage/queue")
                self.assertEqual(cfg["service"]["telemetry"]["resource"]["host.name"], expected_host)

        # Traces pipeline includes transform/redact_traces when otlpReceiver enabled
        self.assertIn("transform/redact_traces", home_cfg["processors"])
        self.assertIn("transform/redact_traces", home_cfg["service"]["pipelines"]["traces"]["processors"])
        # selfTelemetryOtlp periodic OTLP reader present on monitoring-stack
        self.assertIn("periodic", mon_cfg["service"]["telemetry"]["metrics"]["readers"][0])

    def test_clickhouse_access_sql_evaluated(self):
        access = self.rendered["clickhouse_access_sql"]
        self.assertIn("GRANT SELECT ON otel.k8s_entity_intervals TO grafana_readonly_role;", access)
        self.assertIn("GRANT SELECT ON otel.profile_coverage_census_minute TO grafana_readonly_role;", access)
        self.assertIn("GRANT INSERT ON otel_private.otel_profile_cpu_by_workload_1m TO otel_profiles_writer_role;", access)

    @unittest.skipUnless(_docker_image_available(OTEL_CONTRIB_IMAGE), "OTel Contrib Docker image not available locally")
    def test_otelcol_contrib_validates_all_rendered_configs(self):
        validate_otel_yaml(
            self.rendered["central_yaml"],
            env={"CLICKHOUSE_PASSWORD": "test-dummy-password"},
        )
        validate_otel_yaml(
            self.rendered["profiles_ingress_yaml"],
            extra_args=["--feature-gates=+service.profilesSupport"],
            env={"CLICKHOUSE_PROFILES_PASSWORD": "test-dummy-password"},
        )
        validate_otel_yaml(self.rendered["agent_home_yaml"])
        validate_otel_yaml(
            self.rendered["agent_monitoring_yaml"],
            extra_args=["--feature-gates=+filelog.allowFileDeletion"],
        )

    @unittest.skipUnless(_docker_image_available(OTEL_CONTRIB_IMAGE), "OTel Contrib Docker image not available locally")
    def test_otelcol_contrib_runtime_redaction_and_caddy_trace_promotion(self):
        central = yaml.safe_load(self.rendered["central_yaml"])
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]

        cfg = {
            "receivers": {"otlp": {"protocols": {"http": {"endpoint": f"0.0.0.0:{port}"}}}},
            "processors": {
                "transform/redact_traces": central["processors"]["transform/redact_traces"],
                "transform/caddy_trace_context": central["processors"]["transform/caddy_trace_context"],
            },
            "exporters": {"debug": {"verbosity": "detailed"}},
            "service": {
                "telemetry": {"logs": {"level": "info"}, "metrics": {"level": "none"}},
                "pipelines": {
                    "traces": {
                        "receivers": ["otlp"],
                        "processors": ["transform/redact_traces"],
                        "exporters": ["debug"],
                    },
                    "logs": {
                        "receivers": ["otlp"],
                        "processors": ["transform/caddy_trace_context"],
                        "exporters": ["debug"],
                    },
                },
            },
        }
        proc = subprocess.Popen(
            [
                "docker",
                "run",
                "--rm",
                "--pull=never",
                "-p",
                f"127.0.0.1:{port}:{port}",
                OTEL_CONTRIB_IMAGE,
                f"--config=yaml:{yaml.safe_dump(cfg)}",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            trace_payload = json.dumps({
                "resourceSpans": [{
                    "resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "test-svc"}}]},
                    "scopeSpans": [{
                        "spans": [{
                            "traceId": "11111111111111111111111111111111",
                            "spanId": "2222222222222222",
                            "name": "GET /test",
                            "kind": 2,
                            "startTimeUnixNano": "1700000000000000000",
                            "endTimeUnixNano": "1700000000100000000",
                            "attributes": [
                                {"key": "url.query", "value": {"stringValue": "foo=bar&api_key=SECRET1&X-Amz-Signature=SIG2&safe=ok"}},
                                {"key": "url.full", "value": {"stringValue": "https://kestra.home.shdr.ch/api/v1/executions/webhook/aether/myflow/MY_WEBHOOK_SECRET?token=TOK3&keep=1"}},
                                {"key": "url.path", "value": {"stringValue": "/api/v1/executions/webhook/aether/myflow/MY_WEBHOOK_SECRET"}},
                                {"key": "http.request.header.authorization", "value": {"stringValue": "Bearer SECRET_BEARER"}},
                                {"key": "http.request.header.cookie", "value": {"stringValue": "session=SECRET_COOKIE"}},
                                {"key": "http.request.header.set_cookie", "value": {"stringValue": "a=b"}},
                                {"key": "http.request.header.x_api_key", "value": {"stringValue": "KEY_HEADER"}},
                                {"key": "gen_ai.prompt", "value": {"stringValue": "SECRET_PROMPT"}},
                                {"key": "gen_ai.completion", "value": {"stringValue": "SECRET_COMPLETION"}},
                                {"key": "gen_ai.input.messages", "value": {"stringValue": "SECRET_IN"}},
                                {"key": "gen_ai.output.messages", "value": {"stringValue": "SECRET_OUT"}},
                                {"key": "gen_ai.tool.call.arguments", "value": {"stringValue": "SECRET_TOOL"}},
                                {"key": "safe.attr", "value": {"stringValue": "keep-me"}},
                            ],
                        }]
                    }],
                }]
            }).encode()

            started = False
            for _ in range(30):
                if proc.poll() is not None:
                    break
                try:
                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}/v1/traces",
                        data=trace_payload,
                        headers={"Content-Type": "application/json"},
                    )
                    with urllib.request.urlopen(req, timeout=2) as r:
                        self.assertEqual(r.status, 200)
                    started = True
                    break
                except Exception:
                    time.sleep(0.25)
            self.assertTrue(started, "ephemeral otelcol-contrib container did not accept traces")

            log_payload = json.dumps({
                "resourceLogs": [{
                    "resource": {"attributes": [{"key": "host.name", "value": {"stringValue": "link"}}]},
                    "scopeLogs": [{
                        "logRecords": [{
                            "timeUnixNano": "1700000000000000000",
                            "body": {"stringValue": '{"logger":"http.log.access.log0","traceID":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","spanID":"bbbbbbbbbbbbbbbb","status":200}'},
                            "attributes": [{"key": "syslog.identifier", "value": {"stringValue": "caddy"}}],
                        }]
                    }],
                }]
            }).encode()
            log_req = urllib.request.Request(
                f"http://127.0.0.1:{port}/v1/logs",
                data=log_payload,
                headers={"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(log_req, timeout=2) as r:
                self.assertEqual(r.status, 200)
            time.sleep(0.4)
        finally:
            proc.terminate()
            out, err = proc.communicate(timeout=10)

        combined = out + "\n" + err
        for leaked in (
            "SECRET1",
            "SIG2",
            "MY_WEBHOOK_SECRET",
            "TOK3",
            "SECRET_BEARER",
            "SECRET_COOKIE",
            "KEY_HEADER",
            "SECRET_PROMPT",
            "SECRET_COMPLETION",
            "SECRET_IN",
            "SECRET_OUT",
            "SECRET_TOOL",
        ):
            self.assertNotIn(leaked, combined, f"Secret leaked in redacted output: {leaked}")
        self.assertIn("foo=bar&api_key=[REDACTED]&X-Amz-Signature=[REDACTED]&safe=ok", combined)
        self.assertIn("/api/v1/executions/webhook/aether/myflow/[REDACTED]?token=[REDACTED]&keep=1", combined)
        self.assertIn("keep-me", combined)
        self.assertIn("Trace ID: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", combined)
        self.assertIn("Span ID: bbbbbbbbbbbbbbbb", combined)


if __name__ == "__main__":
    unittest.main()
