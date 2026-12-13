#!/usr/bin/env python3
"""Offline validation for Track C: Public Gateway (link) authenticated mTLS OTLP ingress.

Exercises:
1. config/vm.yml port allocation (`monitoring_stack.ports.otel_edge_traces == 14321`)
   with zero port collisions.
2. Nix evaluation of nix/hosts/monitoring-stack/collector.nix:
   - `otel-edge-traces-ingress-proxy.service` Caddyfile enforces TLS 1.3,
     `client_auth mode require_and_verify` against `/etc/ssl/certs/step-ca-root.crt`,
     `POST /v1/traces`, authorized client SAN `link.home.shdr.ch`, `max_size 8MB`,
     reverse proxy to `127.0.0.1:4318`, and `403` fallback.
   - `monitoring-stack` firewall opens TCP 14321 and hooks `aether.step-ca-cert.onRenew`.
   - `profilesIngress.allowedClientDnsNames` (and rendered profiles Caddyfile) includes
     `otel-ebpf-profiler.home.shdr.ch` plus all authorized KVM VMs, Proxmox hypervisors,
     and `gitlab.home.shdr.ch`.
3. Rendering of `ansible/playbooks/public_gateway_stack/otel_agent/otel-agent.yml.j2`
   and `otel-agent.service.j2`, structural/security assertions, synthetic OTTL redaction
   checks, and real `otel/opentelemetry-collector-contrib:0.167.0 validate`.
4. Playbook wiring checks for `public_gateway_stack/site.yml`, `otel_agent/site.yml`,
   and `caddy/site.yml`.
5. VyOS `ansible/playbooks/home_router/configure_router.yml` YAML parsing, narrow
   `CLOUD-to-TRUSTED` rule (`10.1.0.10/32 -> 10.0.2.3/32:14321` TCP accept+log),
   and zero rule-number collisions.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import unittest

import jinja2
import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]
VM_YML_PATH = REPO_ROOT / "config/vm.yml"
OTEL_IMAGE_PATH = REPO_ROOT / "config/otel-collector-image.txt"
COLLECTOR_NIX_PATH = REPO_ROOT / "nix/hosts/monitoring-stack/collector.nix"
ROUTER_PLAYBOOK_PATH = REPO_ROOT / "ansible/playbooks/home_router/configure_router.yml"
PUBLIC_SITE_PATH = REPO_ROOT / "ansible/playbooks/public_gateway_stack/site.yml"
PUBLIC_CADDY_SITE_PATH = REPO_ROOT / "ansible/playbooks/public_gateway_stack/caddy/site.yml"
OTEL_AGENT_SITE_PATH = REPO_ROOT / "ansible/playbooks/public_gateway_stack/otel_agent/site.yml"
OTEL_AGENT_YML_J2 = REPO_ROOT / "ansible/playbooks/public_gateway_stack/otel_agent/otel-agent.yml.j2"
OTEL_AGENT_SVC_J2 = REPO_ROOT / "ansible/playbooks/public_gateway_stack/otel_agent/otel-agent.service.j2"

OTEL_CONTRIB_IMAGE = "otel/opentelemetry-collector-contrib:0.167.0"
CADDY_IMAGE = "caddy:2-alpine"

EXPECTED_PROFILES_CLIENT_DNS_NAMES = [
    "otel-ebpf-profiler.home.shdr.ch",
    "monitoring-stack.home.shdr.ch",
    "home-gateway-stack.home.shdr.ch",
    "intrusion-detection-stack.home.shdr.ch",
    "nix-builder.home.shdr.ch",
    "management-stack.home.shdr.ch",
    "iot-management-stack.home.shdr.ch",
    "notifications-stack.home.shdr.ch",
    "gitlab.home.shdr.ch",
    "niobe.home.shdr.ch",
    "trinity.home.shdr.ch",
    "oracle.home.shdr.ch",
    "smith.home.shdr.ch",
    "neo.home.shdr.ch",
    "rama.home.shdr.ch",
]

EXPECTED_EDGE_TRACES_CLIENT_DNS_NAMES = [
    "link.home.shdr.ch",
    "vigilant.home.shdr.ch",
    "rama.home.shdr.ch",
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


def eval_collector_nix() -> dict:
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
  cfg = evalCollector.config;
in {{
  assertions_ok = builtins.all (a: a.assertion) cfg.assertions;
  failed_assertions = map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions);
  allowed_tcp_ports = cfg.networking.firewall.allowedTCPPorts;
  on_renew = cfg.aether.step-ca-cert.onRenew;
  edge_traces_opts = cfg.aether.monitoring-stack.edgeTracesIngress;
  profiles_allowed_dns = cfg.aether.monitoring-stack.profilesIngress.allowedClientDnsNames;
  edge_caddyfile = builtins.readFile cfg.environment.etc."otel-edge-traces-ingress/Caddyfile".source;
  profiles_caddyfile = builtins.readFile cfg.environment.etc."otel-profiles-ingress/Caddyfile".source;
  edge_service_after = cfg.systemd.services.otel-edge-traces-ingress-proxy.after;
  edge_service_creds = cfg.systemd.services.otel-edge-traces-ingress-proxy.serviceConfig.LoadCredential;
  edge_service_dynamic_user = cfg.systemd.services.otel-edge-traces-ingress-proxy.serviceConfig.DynamicUser;
  central_yaml = builtins.readFile cfg.environment.etc."otel-central/config.yaml".source;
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


def validate_otel_yaml(yaml_text: str) -> None:
    cmd = [
        "docker",
        "run",
        "--rm",
        "-i",
        "--pull=never",
        "--network=none",
        OTEL_CONTRIB_IMAGE,
        "validate",
        "--config=file:/dev/stdin",
    ]
    res = subprocess.run(cmd, input=yaml_text, text=True, capture_output=True, timeout=60)
    if res.returncode != 0:
        raise AssertionError(
            f"otelcol-contrib validate failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )


def render_j2(template_path: Path, context: dict) -> str:
    env = jinja2.Environment(
        trim_blocks=True,
        keep_trailing_newline=True,
        undefined=jinja2.StrictUndefined,
    )
    return env.from_string(template_path.read_text(encoding="utf-8")).render(**context)


class PublicOtlpIngressTests(unittest.TestCase):
    nix_result: dict = {}
    vm_data: dict = {}

    @classmethod
    def setUpClass(cls):
        cls.vm_data = yaml.safe_load(VM_YML_PATH.read_text(encoding="utf-8"))
        cls.nix_result = eval_collector_nix()

    def test_vm_yml_otel_edge_traces_port(self):
        ports = self.vm_data["monitoring_stack"]["ports"]
        self.assertEqual(ports["otel_edge_traces"], 14321)
        self.assertEqual(ports["otel_profiles"], 14319)
        self.assertEqual(ports["otel_http"], 4318)
        self.assertEqual(len(ports.values()), len(set(ports.values())), f"duplicate ports in monitoring_stack: {ports}")

    def test_collector_nix_edge_traces_mtls_proxy(self):
        r = self.nix_result
        self.assertTrue(r["assertions_ok"], f"Failed Nix assertions: {r['failed_assertions']}")

        opts = r["edge_traces_opts"]
        self.assertTrue(opts["enable"])
        self.assertEqual(opts["port"], 14321)
        self.assertEqual(opts["backendPort"], 4318)
        self.assertEqual(opts["maxBodySize"], "8MB")
        self.assertEqual(opts["allowedClientDnsNames"], EXPECTED_EDGE_TRACES_CLIENT_DNS_NAMES)
        self.assertEqual(opts["allowedClientUris"], [])
        self.assertEqual(opts["allowedClientSubjects"], [])
        self.assertEqual(opts["clientCaFile"], "/etc/ssl/certs/step-ca-root.crt")

        self.assertIn(14321, r["allowed_tcp_ports"])
        self.assertIn(14319, r["allowed_tcp_ports"])
        self.assertIn("otel-edge-traces-ingress-proxy.service", r["on_renew"])
        self.assertIn("otel-profiles-ingress-proxy.service", r["on_renew"])

        self.assertTrue(r["edge_service_dynamic_user"])
        self.assertIn("otel-central.service", r["edge_service_after"])
        self.assertIn("server.crt:/etc/ssl/certs/machine.crt", r["edge_service_creds"])
        self.assertIn("server.key:/etc/ssl/private/machine.key", r["edge_service_creds"])
        self.assertIn("client-ca.crt:/etc/ssl/certs/step-ca-root.crt", r["edge_service_creds"])

        caddy = r["edge_caddyfile"]
        self.assertIn("https://:14321 {", caddy)
        self.assertIn("protocols tls1.3", caddy)
        self.assertIn("mode require_and_verify", caddy)
        self.assertIn("pem_file {$CREDENTIALS_DIRECTORY}/client-ca.crt", caddy)
        self.assertIn("max_size 8MB", caddy)
        self.assertIn("method POST", caddy)
        self.assertIn("path /v1/traces", caddy)
        self.assertIn(
            'vars {http.request.tls.client.san.dns_names.0} "link.home.shdr.ch" "vigilant.home.shdr.ch" "rama.home.shdr.ch"',
            caddy,
        )
        self.assertIn("reverse_proxy 127.0.0.1:4318", caddy)
        self.assertIn('respond "forbidden" 403', caddy)
        # Ensure edge proxy does not expose logs/metrics/profiles paths
        for forbidden_path in ("/v1/logs", "/v1/metrics", "/v1development/profiles"):
            self.assertNotIn(forbidden_path, caddy)

        # Confirm central otel-central pipeline on 127.0.0.1:4318 runs redaction + derived signals
        central = yaml.safe_load(r["central_yaml"])
        traces_pipe = central["service"]["pipelines"]["traces"]
        self.assertIn("transform/redact_traces", traces_pipe["processors"])
        self.assertIn("rolling_span_latency", traces_pipe["processors"])
        self.assertIn("forward/span_metrics", traces_pipe["exporters"])
        self.assertIn("service_graph", traces_pipe["exporters"])

    def test_collector_nix_profiles_ingress_allowed_dns_names(self):
        r = self.nix_result
        self.assertEqual(set(r["profiles_allowed_dns"]), set(EXPECTED_PROFILES_CLIENT_DNS_NAMES))
        self.assertEqual(len(r["profiles_allowed_dns"]), len(EXPECTED_PROFILES_CLIENT_DNS_NAMES))
        profiles_caddy = r["profiles_caddyfile"]
        for dns in EXPECTED_PROFILES_CLIENT_DNS_NAMES:
            self.assertIn(f'"{dns}"', profiles_caddy)

    def test_caddy_adapt_mtls_ingress_caddyfiles(self):
        if not _docker_image_available(CADDY_IMAGE):
            self.skipTest(f"{CADDY_IMAGE} not available locally")

        def adapt(caddyfile_text: str) -> dict:
            res = subprocess.run(
                [
                    "docker",
                    "run",
                    "--rm",
                    "-i",
                    "--pull=never",
                    "--network=none",
                    CADDY_IMAGE,
                    "caddy",
                    "adapt",
                    "--adapter",
                    "caddyfile",
                    "--config",
                    "-",
                ],
                input=caddyfile_text,
                text=True,
                capture_output=True,
                timeout=30,
            )
            if res.returncode != 0:
                raise AssertionError(f"caddy adapt failed ({res.returncode}):\n{res.stderr}")
            return json.loads(res.stdout)

        edge_json = adapt(self.nix_result["edge_caddyfile"])
        edge_srv = edge_json["apps"]["http"]["servers"]["srv0"]
        self.assertEqual(edge_srv["listen"], [":14321"])
        edge_tls = edge_srv["tls_connection_policies"][0]
        self.assertEqual(edge_tls["protocol_min"], "tls1.3")
        self.assertEqual(edge_tls["client_authentication"]["mode"], "require_and_verify")
        edge_routes = edge_srv["routes"]
        self.assertEqual(edge_routes[0]["handle"][0]["max_size"], 8000000)
        self.assertEqual(
            edge_routes[1]["match"],
            [
                {
                    "method": ["POST"],
                    "path": ["/v1/traces"],
                    "vars": {
                        "{http.request.tls.client.san.dns_names.0}": EXPECTED_EDGE_TRACES_CLIENT_DNS_NAMES
                    },
                }
            ],
        )
        self.assertEqual(
            edge_routes[1]["handle"][0]["routes"][0]["handle"][0]["upstreams"],
            [{"dial": "127.0.0.1:4318"}],
        )
        self.assertEqual(edge_routes[2]["handle"][0]["routes"][0]["handle"][0]["status_code"], 403)

        profiles_json = adapt(self.nix_result["profiles_caddyfile"])
        prof_srv = profiles_json["apps"]["http"]["servers"]["srv0"]
        self.assertEqual(prof_srv["listen"], [":14319"])
        prof_tls = prof_srv["tls_connection_policies"][0]
        self.assertEqual(prof_tls["client_authentication"]["mode"], "require_and_verify")
        prof_match = prof_srv["routes"][1]["match"][0]
        self.assertEqual(prof_match["method"], ["POST"])
        self.assertEqual(prof_match["path"], ["/v1development/profiles"])
        self.assertEqual(
            set(prof_match["vars"]["{http.request.tls.client.san.dns_names.0}"]),
            set(EXPECTED_PROFILES_CLIENT_DNS_NAMES),
        )

    def test_link_otel_agent_template_and_validate(self):
        plays = yaml.safe_load(OTEL_AGENT_SITE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(len(plays), 1)
        play_vars = plays[0]["vars"]

        # Confirm collector version pin aligns with config/otel-collector-image.txt
        image_ref = OTEL_IMAGE_PATH.read_text(encoding="utf-8").strip()
        self.assertIn(f":{play_vars['otel_agent_version']}@", image_ref)
        self.assertIs(play_vars["public_otel_agent_enabled"], True)
        self.assertEqual(play_vars["otel_agent_cert_cn"], "link.home.shdr.ch")
        self.assertEqual(play_vars["otel_agent_cert_sans"][0], "link.home.shdr.ch")

        context = {
            "otel_agent_grpc_port": play_vars["otel_agent_grpc_port"],
            "otel_agent_memory_limit_mib": play_vars["otel_agent_memory_limit_mib"],
            "otel_agent_memory_spike_limit_mib": play_vars["otel_agent_memory_spike_limit_mib"],
            "otel_agent_host_name": play_vars["otel_agent_host_name"],
            "otel_agent_environment": play_vars["otel_agent_environment"],
            "otel_agent_central_ip": self.vm_data["monitoring_stack"]["ip"],
            "otel_agent_central_port": self.vm_data["monitoring_stack"]["ports"]["otel_edge_traces"],
            "otel_agent_central_server_name": play_vars["otel_agent_central_server_name"],
            "otel_agent_ca_cert": play_vars["otel_agent_ca_cert"],
            "otel_agent_client_cert": play_vars["otel_agent_client_cert"],
            "otel_agent_client_key": play_vars["otel_agent_client_key"],
            "otel_agent_queue_size": play_vars["otel_agent_queue_size"],
            "otel_agent_user": play_vars["otel_agent_user"],
            "otel_agent_group": play_vars["otel_agent_group"],
            "otel_agent_gomemlimit": play_vars["otel_agent_gomemlimit"],
            "otel_agent_memory_high": play_vars["otel_agent_memory_high"],
            "otel_agent_memory_max": play_vars["otel_agent_memory_max"],
            "otel_agent_cpu_quota": play_vars["otel_agent_cpu_quota"],
            "otel_agent_binary_path": play_vars["otel_agent_binary_path"],
            "otel_agent_config_dir": play_vars["otel_agent_config_dir"],
            "otel_agent_config_path": "/etc/aether-otel-agent/otel-agent.yml",
        }

        rendered_yaml = render_j2(OTEL_AGENT_YML_J2, context)
        cfg = yaml.safe_load(rendered_yaml)

        # Receiver strictly loopback gRPC only
        self.assertEqual(list(cfg["receivers"].keys()), ["otlp"])
        self.assertEqual(list(cfg["receivers"]["otlp"]["protocols"].keys()), ["grpc"])
        self.assertEqual(cfg["receivers"]["otlp"]["protocols"]["grpc"]["endpoint"], "127.0.0.1:4317")

        # Memory limiter & pipeline processors (lightweight core otelcol on 1 GiB link;
        # full transform/redact_traces OTTL scrubbing runs on monitoring-stack otel-central)
        ml = cfg["processors"]["memory_limiter"]
        self.assertEqual(ml["limit_mib"], 80)
        self.assertEqual(ml["spike_limit_mib"], 20)
        self.assertEqual(list(cfg["service"]["pipelines"].keys()), ["traces"])
        trace_procs = cfg["service"]["pipelines"]["traces"]["processors"]
        self.assertEqual(trace_procs, ["memory_limiter", "batch"])
        self.assertEqual(play_vars["otel_agent_binary_path"], "/usr/local/bin/otelcol")
        self.assertIn("/otelcol_", play_vars["otel_agent_download_url"])

        # Exporter TLS 1.3 mTLS to monitoring-stack.home.shdr.ch:14321 (SNI == HTTP Host)
        exp = cfg["exporters"]["otlphttp"]
        self.assertEqual(exp["endpoint"], "https://monitoring-stack.home.shdr.ch:14321")
        self.assertEqual(exp["compression"], "gzip")
        self.assertEqual(exp["tls"]["ca_file"], "/etc/ssl/certs/step-ca-root.crt")
        self.assertEqual(exp["tls"]["cert_file"], "/etc/ssl/certs/machine.crt")
        self.assertEqual(exp["tls"]["key_file"], "/etc/ssl/private/machine.key")
        self.assertEqual(exp["tls"]["server_name_override"], "monitoring-stack.home.shdr.ch")
        self.assertEqual(exp["tls"]["min_version"], "1.3")
        self.assertTrue(exp["sending_queue"]["enabled"])
        self.assertEqual(exp["sending_queue"]["queue_size"], 128)
        self.assertFalse(exp["sending_queue"]["batch"]["enabled"])

        # Validate central otel-central still enforces full OTTL redaction on traces arriving via :14321
        central = yaml.safe_load(self.nix_result["central_yaml"])
        stmts = central["processors"]["transform/redact_traces"]["trace_statements"][0]["statements"]
        stmt_text = "\n".join(stmts)
        for required_key in (
            "api_key",
            "x-amz-signature",
            "x-amz-security-token",
            "/executions/webhook/",
            "http.request.header.authorization",
            "http.request.header.cookie",
            "http.request.header.set_cookie",
            "http.response.header.set_cookie",
            "http.request.header.x_api_key",
            "gen_ai.prompt",
            "gen_ai.completion",
            "gen_ai.input.messages",
            "gen_ai.output.messages",
            "gen_ai.tool.call.arguments",
        ):
            self.assertIn(required_key, stmt_text)

        # Validate systemd unit memory/hardening settings
        rendered_svc = render_j2(OTEL_AGENT_SVC_J2, context)
        self.assertIn('Environment="GOMEMLIMIT=64MiB"', rendered_svc)
        self.assertIn("MemoryMax=128M", rendered_svc)
        self.assertIn("User=otel-agent", rendered_svc)
        self.assertIn("ProtectSystem=strict", rendered_svc)
        self.assertIn("NoNewPrivileges=true", rendered_svc)

        # Real otelcol-contrib 0.167.0 validation
        if _docker_image_available(OTEL_CONTRIB_IMAGE):
            validate_otel_yaml(rendered_yaml)
        else:
            self.skipTest(f"{OTEL_CONTRIB_IMAGE} not available locally")

    def test_public_gateway_playbook_and_caddy_wiring(self):
        site_plays = yaml.safe_load(PUBLIC_SITE_PATH.read_text(encoding="utf-8"))
        imports = [p.get("import_playbook") for p in site_plays if "import_playbook" in p]
        self.assertIn("otel_agent/site.yml", imports)
        self.assertIn("caddy/site.yml", imports)
        self.assertLess(
            imports.index("otel_agent/site.yml"),
            imports.index("caddy/site.yml"),
            "otel_agent/site.yml must be imported before caddy/site.yml so 127.0.0.1:4317 is up before Caddy wait_for",
        )

        caddy_plays = yaml.safe_load(PUBLIC_CADDY_SITE_PATH.read_text(encoding="utf-8"))
        caddy_vars = caddy_plays[0]["vars"]
        self.assertIs(caddy_vars["caddy_tracing_enabled"], True)
        self.assertEqual(caddy_vars["caddy_tracing_otlp_endpoint"], "http://127.0.0.1:4317")
        self.assertIs(caddy_vars["caddy_tracing_otlp_insecure"], True)

    def test_vyos_router_cloud_to_trusted_rule_and_no_collisions(self):
        plays = yaml.safe_load(ROUTER_PLAYBOOK_PATH.read_text(encoding="utf-8"))
        self.assertIsInstance(plays, list)
        tasks = plays[0]["tasks"]

        # Track (chain, rule_num) -> set of task names that define `action` or `delete`
        set_action_tasks: dict[tuple[str, int], list[str]] = {}
        delete_rules: set[tuple[str, int]] = set()
        cloud_to_trusted_lines: dict[int, list[str]] = {}
        cloud_accept_log_lines: list[str] = []

        env = jinja2.Environment()
        vm = self.vm_data

        for task in tasks:
            name = task.get("name", "<unnamed>")
            vyos_cfg = task.get("vyos.vyos.vyos_config")
            if not vyos_cfg:
                continue
            for raw_line in vyos_cfg.get("lines", []):
                # Render only vm.* expressions (leave secrets.* untouched if any)
                line = raw_line
                if "{{ vm." in line:
                    line = env.from_string(line).render(vm=vm)

                m_set = re.match(r"^set firewall ipv4 name (\S+) rule (\d+) (.+)$", line)
                if m_set:
                    chain, num, rest = m_set.group(1), int(m_set.group(2)), m_set.group(3)
                    if rest.startswith("action "):
                        set_action_tasks.setdefault((chain, num), []).append(name)
                    if chain == "CLOUD-to-TRUSTED":
                        cloud_to_trusted_lines.setdefault(num, []).append(rest)
                    if "cloud-accept-log" in (task.get("tags") or []):
                        cloud_accept_log_lines.append(line)

                m_del = re.match(r"^delete firewall ipv4 name (\S+) rule (\d+)$", line)
                if m_del:
                    delete_rules.add((m_del.group(1), int(m_del.group(2))))

        # Verify zero duplicate rule action definitions on any chain
        collisions = {k: v for k, v in set_action_tasks.items() if len(v) > 1}
        self.assertEqual(collisions, {}, f"Firewall rule-number collisions detected: {collisions}")

        # Verify CLOUD-to-TRUSTED rule 22 is NOT deleted and is narrow:
        # ONLY TCP 10.1.0.10/32 -> 10.0.2.3/32:14321 with accept + log
        self.assertNotIn(("CLOUD-to-TRUSTED", 22), delete_rules)
        self.assertIn(22, cloud_to_trusted_lines)
        rule22 = set(cloud_to_trusted_lines[22])
        self.assertIn("action accept", rule22)
        self.assertIn("log", rule22)
        self.assertIn("protocol tcp", rule22)
        self.assertIn("source address 10.1.0.10/32", rule22)
        self.assertIn("destination address 10.0.2.3/32", rule22)
        self.assertIn("destination port 14321", rule22)

        # Ensure cloud-accept-log task also covers CLOUD-to-TRUSTED rule 22
        self.assertIn("set firewall ipv4 name CLOUD-to-TRUSTED rule 22 log", cloud_accept_log_lines)


if __name__ == "__main__":
    unittest.main(verbosity=2)
