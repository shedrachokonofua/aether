#!/usr/bin/env python3
"""Offline validation suite for Track F non-Kubernetes host eBPF profiling.

Validates:
1. Nix syntax and offline NixOS module evaluation for nix/modules/otel-profiler.nix
   and nix/modules/base.nix (KVM VM enablement, base-image compatibility,
   Proxmox LXC default-off + forced-enable assertion refusal, morpheus airgap).
2. Ansible role host_ebpf_profiler template rendering for both a Proxmox
   hypervisor (niobe) and the Fedora KVM VM (gitlab): YAML structure, exact
   6 least-privilege Linux capabilities, zero privileged mode, mTLS paths,
   resource limits, and shared-kernel LXC accounting policy.
3. ansible-playbook --syntax-check on setup_host_monitoring_agents.yml and
   gitlab/site.yml, plus explicit host exclusion assertions.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import unittest
from pathlib import Path

import jinja2
import yaml

ROOT = Path(__file__).resolve().parents[1]
OTEL_PROFILER_NIX = ROOT / "nix/modules/otel-profiler.nix"
BASE_NIX = ROOT / "nix/modules/base.nix"
MORPHEUS_NIX = ROOT / "nix/hosts/morpheus/default.nix"
VM_YML = ROOT / "config/vm.yml"

ROLE_DIR = ROOT / "ansible/roles/host_ebpf_profiler"
ROLE_DEFAULTS = ROLE_DIR / "defaults/main.yml"
ROLE_TASKS = ROLE_DIR / "tasks/main.yml"
ROLE_CONFIG_TPL = ROLE_DIR / "templates/config.yaml.j2"
ROLE_UNIT_TPL = ROLE_DIR / "templates/otel-profiler.service.j2"

PLAYBOOK_PROXMOX = ROOT / "ansible/playbooks/setup_host_monitoring_agents.yml"
PLAYBOOK_GITLAB = ROOT / "ansible/playbooks/gitlab/site.yml"
INVENTORY = ROOT / "ansible/inventory/hosts.yml"

EXPECTED_IMAGE = (
    "docker.io/otel/opentelemetry-collector-ebpf-profiler:0.167.0"
    "@sha256:03ac5a8e7efb99236b110e52327d5c3c43b789f3e67d7505fb7c0c68f15bc7d1"
)
EXPECTED_CAPS = [
    "BPF",
    "PERFMON",
    "SYSLOG",
    "SYS_RESOURCE",
    "SYS_PTRACE",
    "CHECKPOINT_RESTORE",
]
REQUIRED_EXCLUDED_HOSTS = {
    "backup-stack",
    "router",
    "link",
    "vigilant",
    "morpheus",
}
PROXMOX_HYPERVISORS = {"niobe", "trinity", "oracle", "smith", "neo"}


def run_cmd(cmd: list[str], cwd: Path = ROOT) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd),
        capture_output=True,
        text=True,
        check=False,
    )


def nix_eval_json(expr: str) -> dict:
    proc = run_cmd(
        [
            "nix",
            "eval",
            "--offline",
            "--option",
            "eval-cache",
            "false",
            "--impure",
            "--json",
            "--expr",
            expr,
        ]
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"nix eval failed (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return json.loads(proc.stdout)


def load_role_context(
    inventory_hostname: str,
    host_role: str,
    shared_kernel_lxcs: bool,
) -> dict:
    vm = yaml.safe_load(VM_YML.read_text(encoding="utf-8"))
    defaults = yaml.safe_load(ROLE_DEFAULTS.read_text(encoding="utf-8"))
    env = jinja2.Environment(undefined=jinja2.StrictUndefined)
    env.filters["bool"] = lambda v: bool(v)

    base_ctx = {
        "inventory_hostname": inventory_hostname,
        "vm": vm,
        "secrets": {"step_ca": {"provisioner_password": "redacted-test-password"}},
    }
    resolved = dict(defaults)
    resolved["host_ebpf_profiler_host_role"] = host_role
    resolved["host_ebpf_profiler_shared_kernel_lxcs"] = shared_kernel_lxcs

    for k, v in list(resolved.items()):
        if isinstance(v, str) and "{{" in v:
            resolved[k] = env.from_string(v).render(**base_ctx, **resolved)
    resolved.update(base_ctx)
    return resolved


def render_template(path: Path, ctx: dict) -> str:
    env = jinja2.Environment(
        trim_blocks=True,
        keep_trailing_newline=True,
        undefined=jinja2.StrictUndefined,
    )
    env.filters["bool"] = lambda v: bool(v)
    return env.from_string(path.read_text(encoding="utf-8")).render(**ctx)


class NixOtelProfilerModuleTest(unittest.TestCase):
    def test_nix_syntax_parse(self):
        for nix_file in (OTEL_PROFILER_NIX, BASE_NIX):
            proc = run_cmd(["nix-instantiate", "--parse", str(nix_file)])
            self.assertEqual(
                proc.returncode,
                0,
                f"nix-instantiate --parse failed for {nix_file}:\n{proc.stderr}",
            )

    def test_kvm_vm_enables_profiler_with_expected_config_and_step_ca_hook(self):
        expr = f"""
        let
          fl = builtins.getFlake ("path:" + toString {ROOT});
          lib = fl.inputs.nixos.lib;
          fakeFacts = {{
            vm.monitoring_stack = {{
              name = "monitoring-stack";
              ip = "10.0.2.3";
              ports.otel_profiles = 14319;
            }};
            infra.step_ca_internal_url = "https://10.0.2.15:8443";
          }};
          sys = lib.nixosSystem {{
            system = "x86_64-linux";
            specialArgs = {{ facts = fakeFacts; }};
            modules = [
              {ROOT}/nix/modules/vm-common.nix
              {ROOT}/nix/modules/base.nix
              {ROOT}/nix/modules/step-ca-cert.nix
              {{
                networking.hostName = "nix-builder";
                aether.base.sshCaPubKey = "ecdsa-sha2-nistp256 AAAA";
                aether.step-ca-cert.enable = true;
                fileSystems."/" = {{ device = "/dev/vda"; fsType = "ext4"; }};
                boot.loader.grub.device = "nodev";
              }}
            ];
          }};
          failedAssertions = map (a: a.message) (builtins.filter (a: !a.assertion) sys.config.assertions);
          svc = sys.config.systemd.services.otel-profiler;
        in {{
          enable = sys.config.aether.otel-profiler.enable;
          failedAssertions = failedAssertions;
          podmanEnabled = sys.config.virtualisation.podman.enable;
          kptrRestrict = sys.config.boot.kernel.sysctl."kernel.kptr_restrict";
          onRenew = sys.config.aether.step-ca-cert.onRenew;
          memoryMax = svc.serviceConfig.MemoryMax;
          cpuQuota = svc.serviceConfig.CPUQuota;
          execStart = svc.serviceConfig.ExecStart;
          conditionPathExists = svc.unitConfig.ConditionPathExists;
          settings = sys.config.aether.otel-profiler.settings;
        }}
        """
        res = nix_eval_json(expr)
        self.assertTrue(res["enable"])
        self.assertEqual(res["failedAssertions"], [])
        self.assertTrue(res["podmanEnabled"])
        self.assertEqual(res["kptrRestrict"], 1)
        self.assertIn("otel-profiler.service", res["onRenew"])
        self.assertEqual(res["memoryMax"], "512M")
        self.assertEqual(res["cpuQuota"], "25%")
        self.assertEqual(
            set(res["conditionPathExists"]),
            {
                "/etc/ssl/certs/step-ca-root.crt",
                "/etc/ssl/certs/machine.crt",
                "/etc/ssl/private/machine.key",
            },
        )

        exec_start = res["execStart"]
        self.assertNotIn("--privileged", exec_start)
        self.assertIn("--pid=host", exec_start)
        self.assertIn("--read-only", exec_start)
        self.assertIn("--security-opt=no-new-privileges:true", exec_start)
        self.assertIn("--cap-drop=ALL", exec_start)
        self.assertEqual(re.findall(r"--cap-add=([A-Z_]+)", exec_start), EXPECTED_CAPS)
        self.assertIn("--add-host=monitoring-stack.home.shdr.ch:10.0.2.3", exec_start)
        self.assertIn("GOMEMLIMIT=200MiB", exec_start)
        self.assertIn("/sys/kernel/tracing:/sys/kernel/tracing:ro", exec_start)
        self.assertIn(EXPECTED_IMAGE, exec_start)
        self.assertIn("--feature-gates=+service.profilesSupport", exec_start)

        settings = res["settings"]
        self.assertEqual(settings["receivers"]["profiling"]["samples_per_second"], 19)
        self.assertEqual(settings["receivers"]["profiling"]["reporter_interval"], "15s")
        self.assertEqual(settings["processors"]["memory_limiter"]["limit_mib"], 256)
        self.assertEqual(settings["processors"]["memory_limiter"]["spike_limit_mib"], 64)

        attrs = {a["key"]: a["value"] for a in settings["processors"]["resource"]["attributes"]}
        self.assertEqual(attrs["host.name"], "nix-builder")
        self.assertEqual(attrs["service.namespace"], "host")
        self.assertEqual(attrs["deployment.environment.name"], "home")
        self.assertEqual(attrs["aether.profile.scope"], "host")

        exporter = settings["exporters"]["otlp_http/profiles"]
        self.assertEqual(exporter["endpoint"], "https://monitoring-stack.home.shdr.ch:14319")
        self.assertEqual(exporter["tls"]["min_version"], "1.3")
        self.assertEqual(exporter["tls"]["ca_file"], "/etc/otel-profiler/ca/step-ca-root.crt")
        self.assertEqual(exporter["tls"]["cert_file"], "/etc/otel-profiler/tls/machine.crt")
        self.assertEqual(exporter["tls"]["key_file"], "/etc/otel-profiler/tls/machine.key")

    def test_vm_base_image_evaluates_without_facts_or_step_ca_module(self):
        expr = f"""
        let
          fl = builtins.getFlake ("path:" + toString {ROOT});
          lib = fl.inputs.nixos.lib;
          sys = lib.nixosSystem {{
            system = "x86_64-linux";
            modules = [
              {ROOT}/nix/modules/vm-common.nix
              {ROOT}/nix/modules/base.nix
              {{
                networking.hostName = "nixos";
                aether.base.sshCaPubKey = "ecdsa-sha2-nistp256 AAAA";
                fileSystems."/" = {{ device = "/dev/vda"; fsType = "ext4"; }};
                boot.loader.grub.device = "nodev";
              }}
            ];
          }};
        in {{
          enable = sys.config.aether.otel-profiler.enable;
          receiverHost = sys.config.aether.otel-profiler.receiverHost;
          receiverPort = sys.config.aether.otel-profiler.receiverPort;
          failedAssertions = map (a: a.message) (builtins.filter (a: !a.assertion) sys.config.assertions);
        }}
        """
        res = nix_eval_json(expr)
        self.assertTrue(res["enable"])
        self.assertEqual(res["receiverHost"], "10.0.2.3")
        self.assertEqual(res["receiverPort"], 14319)
        self.assertEqual(res["failedAssertions"], [])

    def test_proxmox_lxc_disables_profiler_by_default_and_refuses_forced_enable(self):
        expr = f"""
        let
          fl = builtins.getFlake ("path:" + toString {ROOT});
          lib = fl.inputs.nixos.lib;
          lxcDefault = lib.nixosSystem {{
            system = "x86_64-linux";
            modules = [
              ({{ modulesPath, ... }}: {{ imports = [ (modulesPath + "/virtualisation/proxmox-lxc.nix") ]; }})
              {ROOT}/nix/modules/base.nix
              {{
                networking.hostName = "openbao";
                aether.base.sshCaPubKey = "ecdsa-sha2-nistp256 AAAA";
              }}
            ];
          }};
          lxcForced = lib.nixosSystem {{
            system = "x86_64-linux";
            modules = [
              ({{ modulesPath, ... }}: {{ imports = [ (modulesPath + "/virtualisation/proxmox-lxc.nix") ]; }})
              {ROOT}/nix/modules/base.nix
              {{
                networking.hostName = "openbao";
                aether.base.sshCaPubKey = "ecdsa-sha2-nistp256 AAAA";
                aether.otel-profiler.enable = lib.mkForce true;
              }}
            ];
          }};
        in {{
          defaultEnable = lxcDefault.config.aether.otel-profiler.enable;
          defaultHasUnit = lxcDefault.config.systemd.services ? otel-profiler;
          defaultFailed = map (a: a.message) (builtins.filter (a: !a.assertion) lxcDefault.config.assertions);
          forcedEnable = lxcForced.config.aether.otel-profiler.enable;
          forcedFailed = map (a: a.message) (builtins.filter (a: !a.assertion) lxcForced.config.assertions);
        }}
        """
        res = nix_eval_json(expr)
        self.assertFalse(res["defaultEnable"])
        self.assertFalse(res["defaultHasUnit"])
        self.assertEqual(res["defaultFailed"], [])

        self.assertTrue(res["forcedEnable"])
        self.assertTrue(
            any("Proxmox LXC" in m and "double-sampling" in m for m in res["forcedFailed"]),
            f"Expected LXC double-sampling assertion failure, got: {res['forcedFailed']}",
        )

    def test_morpheus_airgap_excludes_base_and_profiler(self):
        morpheus_src = MORPHEUS_NIX.read_text(encoding="utf-8")
        self.assertNotIn("base.nix", morpheus_src)
        self.assertNotIn("otel-profiler", morpheus_src)


class AnsibleHostProfilerRoleTest(unittest.TestCase):
    def _validate_rendered_pair(self, host: str, role: str, shared_lxcs: bool):
        ctx = load_role_context(host, role, shared_lxcs)
        cfg_text = render_template(ROLE_CONFIG_TPL, ctx)
        unit_text = render_template(ROLE_UNIT_TPL, ctx)

        cfg = yaml.safe_load(cfg_text)
        self.assertIsInstance(cfg, dict)

        # Receiver & sampling
        self.assertEqual(cfg["receivers"]["profiling"]["samples_per_second"], 19)
        self.assertEqual(cfg["receivers"]["profiling"]["reporter_interval"], "15s")

        # Memory limiter
        self.assertEqual(cfg["processors"]["memory_limiter"]["limit_mib"], 256)
        self.assertEqual(cfg["processors"]["memory_limiter"]["spike_limit_mib"], 64)

        # Resource attributes
        attrs = {a["key"]: a["value"] for a in cfg["processors"]["resource"]["attributes"]}
        self.assertEqual(attrs["host.name"], host)
        self.assertEqual(attrs["service.namespace"], "host")
        self.assertEqual(attrs["deployment.environment.name"], "home")
        self.assertEqual(attrs["aether.profile.scope"], "host")
        self.assertEqual(attrs["aether.host.role"], role)
        if shared_lxcs:
            self.assertIs(attrs.get("aether.shared_kernel_lxcs"), True)
            self.assertIn("NO DOUBLE SAMPLING", cfg_text)
            self.assertIn("All 10 Proxmox LXCs", cfg_text)
        else:
            self.assertNotIn("aether.shared_kernel_lxcs", attrs)

        # mTLS OTLP/HTTP exporter
        exporter = cfg["exporters"]["otlp_http/profiles"]
        self.assertEqual(exporter["endpoint"], "https://monitoring-stack.home.shdr.ch:14319")
        self.assertEqual(exporter["tls"]["min_version"], "1.3")
        self.assertEqual(exporter["tls"]["ca_file"], "/etc/otel-profiler/ca/step-ca-root.crt")
        self.assertEqual(exporter["tls"]["cert_file"], "/etc/otel-profiler/tls/machine.crt")
        self.assertEqual(exporter["tls"]["key_file"], "/etc/otel-profiler/tls/machine.key")
        self.assertEqual(exporter["tls"]["reload_interval"], "15m")

        # Pipeline wiring
        pipe = cfg["service"]["pipelines"]["profiles"]
        self.assertEqual(pipe["receivers"], ["profiling"])
        self.assertEqual(pipe["processors"], ["memory_limiter", "resource"])
        self.assertEqual(pipe["exporters"], ["otlp_http/profiles"])

        # Systemd unit hardening & container flags
        self.assertNotIn("privileged", unit_text.lower())
        self.assertIn("--pid=host", unit_text)
        self.assertIn("--read-only", unit_text)
        self.assertIn("--security-opt=no-new-privileges:true", unit_text)
        self.assertIn("--cap-drop=ALL", unit_text)
        self.assertEqual(re.findall(r"--cap-add=([A-Z_]+)", unit_text), EXPECTED_CAPS)
        self.assertIn("--add-host=monitoring-stack.home.shdr.ch:10.0.2.3", unit_text)
        self.assertIn("-v /sys/kernel/tracing:/sys/kernel/tracing:ro", unit_text)
        self.assertIn("-v /etc/ssl/certs/step-ca-root.crt:/etc/otel-profiler/ca/step-ca-root.crt:ro", unit_text)
        self.assertIn("-v /etc/ssl/certs/machine.crt:/etc/otel-profiler/tls/machine.crt:ro", unit_text)
        self.assertIn("-v /etc/ssl/private/machine.key:/etc/otel-profiler/tls/machine.key:ro", unit_text)
        self.assertIn("MemoryMax=512M", unit_text)
        self.assertIn("CPUQuota=25%", unit_text)
        self.assertIn("GOMEMLIMIT=200MiB", unit_text)
        self.assertIn(EXPECTED_IMAGE, unit_text)
        self.assertIn("--feature-gates=+service.profilesSupport", unit_text)

    def test_render_proxmox_hypervisor_niobe(self):
        self._validate_rendered_pair("niobe", "proxmox_hypervisor", True)

    def test_render_gitlab_fedora_vm(self):
        self._validate_rendered_pair("gitlab", "vm", False)

    def test_role_exclusions_and_sysctl_dropin(self):
        defaults = yaml.safe_load(ROLE_DEFAULTS.read_text(encoding="utf-8"))
        excluded = set(defaults["host_ebpf_profiler_excluded_hosts"])
        self.assertTrue(
            REQUIRED_EXCLUDED_HOSTS.issubset(excluded),
            f"Missing required excluded hosts: {REQUIRED_EXCLUDED_HOSTS - excluded}",
        )
        self.assertEqual(defaults["host_ebpf_profiler_sysctl_path"], "/etc/sysctl.d/90-otel-profiler.conf")
        self.assertIs(defaults["host_ebpf_profiler_enabled"], False)

        tasks_text = ROLE_TASKS.read_text(encoding="utf-8")
        self.assertIn("kernel.kptr_restrict = 1", tasks_text)
        self.assertIn("host_ebpf_profiler_excluded_hosts", tasks_text)
        self.assertIn("ansible_virtualization_type", tasks_text)

    def test_playbooks_wire_role_and_pass_syntax_check(self):
        pve_plays = yaml.safe_load(PLAYBOOK_PROXMOX.read_text(encoding="utf-8"))
        self.assertEqual(len(pve_plays), 1)
        self.assertEqual(set(pve_plays[0]["hosts"]), PROXMOX_HYPERVISORS)
        self.assertTrue(set(pve_plays[0]["hosts"]).isdisjoint(REQUIRED_EXCLUDED_HOSTS))
        pve_roles = pve_plays[0]["roles"]
        profiler_entries = [
            r for r in pve_roles if isinstance(r, dict) and r.get("role") == "host_ebpf_profiler"
        ]
        self.assertEqual(len(profiler_entries), 1)
        self.assertIn("ebpf-profiler", profiler_entries[0]["tags"])
        self.assertEqual(profiler_entries[0]["vars"]["host_ebpf_profiler_host_role"], "proxmox_hypervisor")
        self.assertIs(profiler_entries[0]["vars"]["host_ebpf_profiler_shared_kernel_lxcs"], True)

        gitlab_plays = yaml.safe_load(PLAYBOOK_GITLAB.read_text(encoding="utf-8"))
        self.assertEqual(gitlab_plays[0]["hosts"], "gitlab")
        gitlab_profiler = [
            r for r in gitlab_plays[0]["roles"] if isinstance(r, dict) and r.get("role") == "host_ebpf_profiler"
        ]
        self.assertEqual(len(gitlab_profiler), 1)
        self.assertIn("ebpf-profiler", gitlab_profiler[0]["tags"])
        self.assertEqual(gitlab_profiler[0]["vars"]["host_ebpf_profiler_host_role"], "vm")
        self.assertIs(gitlab_profiler[0]["vars"]["host_ebpf_profiler_shared_kernel_lxcs"], False)

        env = os.environ.copy()
        env["ANSIBLE_ROLES_PATH"] = str(ROOT / "ansible/roles")
        for playbook in (PLAYBOOK_PROXMOX, PLAYBOOK_GITLAB):
            proc = subprocess.run(
                [
                    "ansible-playbook",
                    "-i",
                    str(INVENTORY),
                    "--syntax-check",
                    str(playbook),
                ],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"ansible-playbook --syntax-check failed for {playbook}:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
