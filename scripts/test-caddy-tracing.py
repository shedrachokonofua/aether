#!/usr/bin/env python3
"""Offline regression test for Caddy tracing in the home and public templates.

Render with synthetic variables in both tracing modes. Check upstream
routes, span placement, exclusion hygiene, auth ordering, sampler defaults,
and context handling. Use scripts/test-caddy-tracing-replay.py for adaptation,
validation, and request/redaction replay.
"""

import json
import re
import runpy
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
RENDERER = ROOT / "nix/hosts/home-gateway-stack/render-caddyfile.py"
PUBLIC_SITE_YML = ROOT / "ansible/playbooks/public_gateway_stack/caddy/site.yml"
HOME_TEMPLATE = ROOT / "ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2"
HOME_NIX = ROOT / "nix/hosts/home-gateway-stack/default.nix"

REQUIRED_PUBLIC_STRIP_HEADERS = [
    "Traceparent",
    "Tracestate",
    "Baggage",
    "B3",
    "X-B3-Traceid",
    "X-B3-Spanid",
    "X-B3-Parentspanid",
    "X-B3-Sampled",
    "X-B3-Flags",
    "Uber-Trace-Id",
    "X-Ot-Span-Context",
    "X-Envoy-Force-Trace",
    "X-Client-Trace-Id",
]

EXPECTED_PUBLIC_SPANS = {
    "public_edge_tv",
    "public_edge_nextcloud",
    "public_edge_seven30",
    "public_edge_attaining",
    "public_edge_auth",
    "public_edge_shdrch",
    "public_edge_helios",
    "public_edge_ai",
    "public_edge_pdf",
    "public_edge_shdrch_wildcard",
}


def ports(*names):
    return {"ports": {n: 1000 + i for i, n in enumerate(names)}}


def svc(*names):
    return {"ip": "192.0.2.10", **ports(*names)}


SLUGS = ["orion", "cicada", "helios", "pharos", "deskplane", "assay", "meridian", "minos", "mnemo"]
VARS = {
    "tf_outputs": {
        "cloudflare_caddy_home_token": {"value": "stub"},
        "cloudflare_caddy_public_token": {"value": "stub"},
        "home_gateway_tailscale_ip": {"value": "192.0.2.99"},
    },
    "crowdsec_bouncer_api_key": "stub",
    "secrets": {"turmeric": {"edge": {s: {"project": "p", "credential": "c"} for s in SLUGS}}},
    "vm": {
        "home_gateway_stack": svc("oauth2_proxy", "unifi_admin", "rotating_proxy_metrics", "caddy_iot", "caddy_public_tls"),
        "adguard_secondary": {"vip": "192.0.2.11"},
        "seaweedfs": svc("filer", "s3", "master"),
        "monitoring_stack": svc("otel_http", "otel_grpc", "otel_metrics", "clickhouse", "fleet"),
        "gitlab": svc("gitlab_registry", "gitlab_pages"),
        "iot_management_stack": svc("home_assistant", "zwavejs", "matter_server"),
        "notifications_stack": svc("ntfy", "apprise"),
        "keycloak": svc("http"),
        "openbao": svc("https"),
        "backup_stack": svc("backrest"),
    },
}


def render(kind, enabled, **extra):
    renderer = RENDERER
    template = ROOT / f"ansible/playbooks/{kind}_gateway_stack/caddy/Caddyfile.j2"
    if kind == "public":
        import jinja2

        env = jinja2.Environment(trim_blocks=True, keep_trailing_newline=True, undefined=jinja2.StrictUndefined)
        # The fixture passes native booleans for Ansible's bool filter.
        env.filters["bool"] = bool
        return env.from_string(template.read_text()).render(**VARS, caddy_tracing_enabled=enabled, **extra)
    with tempfile.TemporaryDirectory() as d:
        vars_path, out = Path(d) / "vars.json", Path(d) / "out"
        vars_path.write_text(json.dumps({**VARS, "caddy_tracing_enabled": enabled, **extra}))
        argv, sys.argv = sys.argv, [str(renderer), str(template), str(vars_path), str(out)]
        try:
            runpy.run_path(str(renderer), run_name="__main__")
        finally:
            sys.argv = argv
        return out.read_text()


class Node:
    def __init__(self, header, parent):
        self.header, self.parent, self.children = header, parent, []

    def walk(self):
        yield self
        for c in self.children:
            yield from c.walk()

    def ancestors(self):
        n = self.parent
        while n is not None and n.header is not None:
            yield n
            n = n.parent


def parse(text):
    root = Node(None, None)
    cur = root
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line == "}":
            assert cur.parent is not None, "unbalanced }"
            cur = cur.parent
        elif line == "{" or line.endswith(" {"):
            n = Node(line[:-1].strip() or "{", cur)
            cur.children.append(n)
            cur = n
        else:
            cur.children.append(Node(line, cur))
    assert cur is root, "unclosed block"
    return root


def is_tracing(n):
    return n.header == "tracing {" or n.header.startswith("tracing")


def spans(root):
    return [
        c.header.split()[1]
        for n in root.walk()
        if n.header and n.header.startswith("tracing")
        for c in n.children
        if c.header.startswith("span ")
    ]


def routes(root):
    """Per top-level site/snippet: set of address-free proxy upstreams and handlers."""
    out = {}
    for top in root.children:
        upstreams = {n.header for n in top.walk() if n.header.startswith("reverse_proxy ")}
        if upstreams:
            out[top.header] = upstreams
    return out


class CaddyTracingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.r = {}
        for kind in ("home", "public"):
            for mode in (False, True):
                cls.r[kind, mode] = render(kind, mode)
        cls.r["public-pqc", False] = render("public", False, metatron_pqc_guard_enabled=True)
        cls.r["public-pqc", True] = render("public", True, metatron_pqc_guard_enabled=True)

    def trees(self):
        return {k: parse(v) for k, v in self.r.items()}

    def test_off_has_no_tracing(self):
        for k, text in self.r.items():
            if k[1] is False:
                uncommented = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
                for word in ("tracing", "trace_exclude", "public_tracing_exclude", "span "):
                    self.assertNotIn(word, uncommented, (k, word))
                if k[0] == "home":
                    self.assertNotIn("public_edge_strip", uncommented, k)
                else:
                    # P0 security invariant: public edge strips untrusted trace/baggage headers even with tracing off.
                    self.assertIn("(public_edge_strip_trace_headers)", uncommented, k)
                    self.assertIn("import public_edge_strip_trace_headers", uncommented, k)

    def test_on_has_tracing(self):
        for k, text in self.r.items():
            if k[1] is True:
                self.assertIn("span ", text, k)

    def test_imports_resolve(self):
        for k, root in self.trees().items():
            snippets = {t.header.split()[0] for t in root.children if t.header.startswith("(")}
            snippets = {s.strip("()") for s in snippets}
            for n in root.walk():
                if n.header and n.header.startswith("import "):
                    self.assertIn(n.header.split()[1], snippets, (k, n.header))

    def test_public_strips_untrusted_context_before_tracing_and_proxy(self):
        for key in (("public", False), ("public", True), ("public-pqc", False), ("public-pqc", True)):
            root = self.trees()[key]
            snip = [t for t in root.children if t.header == "(public_edge_strip_trace_headers)"]
            self.assertEqual(len(snip), 1, key)
            stripped = {c.header.split()[1] for c in snip[0].children if c.header.startswith("request_header -")}
            for h in REQUIRED_PUBLIC_STRIP_HEADERS:
                self.assertIn("-" + h, stripped, (key, h))

            for site in root.children:
                if site.header.startswith("(") or site.header == "{":
                    continue
                site_text = "\n".join(n.header for n in site.walk())
                if "reverse_proxy" not in site_text:
                    continue
                site_routes = [n for n in site.walk() if n.header == "route"]
                self.assertTrue(site_routes, (key, site.header, "missing route block"))
                found_strip = False
                for route in site_routes:
                    heads = [c.header for c in route.children]
                    if "import public_edge_strip_trace_headers" not in heads:
                        continue
                    found_strip = True
                    strip_idx = heads.index("import public_edge_strip_trace_headers")
                    for i, c in enumerate(route.children):
                        if any(is_tracing(n) or n.header.startswith("reverse_proxy") for n in c.walk()):
                            self.assertGreater(i, strip_idx, (key, site.header, c.header))
                self.assertTrue(found_strip, (key, site.header, "reverse_proxy site did not strip trace headers"))

    def test_public_controlled_sampling_and_per_route_spans(self):
        plays = yaml.safe_load(PUBLIC_SITE_YML.read_text())
        self.assertIsInstance(plays, list)
        play = plays[0]
        play_vars = play["vars"]

        self.assertIs(play_vars["caddy_tracing_enabled"], True)
        sampler = str(play_vars["caddy_tracing_sampler"]).lower()
        self.assertEqual(sampler, "traceidratio")
        self.assertNotEqual(sampler, "always_on")
        self.assertFalse(sampler.startswith("parentbased_"))

        sampler_arg = float(play_vars["caddy_tracing_sampler_arg"])
        self.assertGreater(sampler_arg, 0.0)
        self.assertLessEqual(sampler_arg, 1.0)

        env_tasks = [t for t in play["tasks"] if t.get("copy", {}).get("dest") == "/etc/caddy/otel.env"]
        self.assertEqual(len(env_tasks), 1)
        env_content = env_tasks[0]["copy"]["content"]
        self.assertIn("OTEL_TRACES_SAMPLER_ARG=", env_content)
        self.assertIn("OTEL_PROPAGATORS=tracecontext", env_content)
        self.assertNotIn("baggage", env_content.lower())

        for key in (("public", True), ("public-pqc", True)):
            root = self.trees()[key]
            found_spans = spans(root)
            self.assertNotIn("public_edge_proxied", found_spans, key)
            self.assertEqual(set(found_spans), EXPECTED_PUBLIC_SPANS, key)
            for s in found_spans:
                self.assertNotIn("{", s, (key, s))
                self.assertNotIn("}", s, (key, s))

    def test_home_keeps_inbound_context(self):
        self.assertNotIn("request_header -Traceparent", self.r["home", True])
        self.assertNotIn("public_edge_strip_trace_headers", self.r["home", True])

    def test_home_zero_raw_tracing_and_every_span_respects_exclude(self):
        # Raw home template must only define `tracing {` inside the traced_proxy macro.
        raw_tracing_lines = [
            (idx, line.strip())
            for idx, line in enumerate(HOME_TEMPLATE.read_text().splitlines(), 1)
            if re.match(r"^tracing\s*\{", line.strip())
        ]
        self.assertEqual(len(raw_tracing_lines), 1, f"found raw tracing blocks bypassing traced_proxy: {raw_tracing_lines}")

        root = self.trees()["home", True]
        traced_nodes = [n for n in root.walk() if n.header and is_tracing(n)]
        self.assertGreater(len(traced_nodes), 20)
        for t in traced_nodes:
            self.assertEqual(t.parent.header, "handle", f"tracing outside handle: {t.parent.header}")
            grandparent = t.parent.parent
            idx = grandparent.children.index(t.parent)
            self.assertGreater(idx, 0, f"traced handle missing preceding @trace_exclude handle under {grandparent.header}")
            prev = grandparent.children[idx - 1]
            self.assertEqual(
                prev.header,
                "handle @trace_exclude",
                f"traced handle under {grandparent.header} not preceded by handle @trace_exclude (got {prev.header})",
            )

        # Ensure rewrite-based routes (siren.home.shdr.ch, @attaining) do not rewrite paths before @trace_exclude runs.
        for site in root.children:
            if site.header == "siren.home.shdr.ch":
                top_directives = [c.header for c in site.children]
                self.assertFalse(
                    any(h.startswith("rewrite ") for h in top_directives),
                    "siren.home.shdr.ch must run rewrite inside handle @trace_exclude / handle, not before @trace_exclude",
                )
        public_handlers = [t for t in root.children if t.header == "(public_edge_handlers)"][0]
        attaining_handle = [c for c in public_handlers.children if c.header == "handle @attaining"][0]
        self.assertFalse(
            any(c.header.startswith("rewrite ") for c in attaining_handle.children),
            "@attaining must run rewrite inside handle @trace_exclude / handle, not before @trace_exclude",
        )

    def test_home_forward_auth_precedes_tracing(self):
        root = self.trees()["home", True]
        auth_routes_checked = []

        # Site-level forward_auth routes (seaweed, master.seaweed, jupyter, comfyui, llama-swap, temporal)
        expected_lan_auth_sites = {
            "seaweed.home.shdr.ch",
            "master.seaweed.home.shdr.ch",
            "jupyter.home.shdr.ch",
            "comfyui.home.shdr.ch",
            "llama-swap.home.shdr.ch",
            "temporal.home.shdr.ch",
        }
        for site in root.children:
            if site.header not in expected_lan_auth_sites:
                continue
            route_blocks = [n for n in site.walk() if n.header == "route"]
            self.assertEqual(len(route_blocks), 1, site.header)
            children = route_blocks[0].children
            auth_indices = [i for i, c in enumerate(children) if c.header == "import lan_forward_auth"]
            tracing_indices = [i for i, c in enumerate(children) if any(is_tracing(n) for n in c.walk())]
            self.assertEqual(len(auth_indices), 1, site.header)
            self.assertEqual(len(tracing_indices), 1, site.header)
            self.assertLess(auth_indices[0], tracing_indices[0], site.header)
            auth_routes_checked.append(site.header)
        self.assertEqual(set(auth_routes_checked), expected_lan_auth_sites)

        # Public-edge forward_auth routes (@pdf, @helios)
        public_handlers = [t for t in root.children if t.header == "(public_edge_handlers)"][0]
        for target_handle in ("handle @pdf", "handle @helios"):
            node = [c for c in public_handlers.children if c.header == target_handle][0]
            route_blocks = [n for n in node.walk() if n.header == "route"]
            self.assertEqual(len(route_blocks), 1, target_handle)
            children = route_blocks[0].children
            auth_indices = [i for i, c in enumerate(children) if c.header.startswith("forward_auth ")]
            tracing_indices = [i for i, c in enumerate(children) if any(is_tracing(n) for n in c.walk())]
            self.assertEqual(len(auth_indices), 1, target_handle)
            self.assertEqual(len(tracing_indices), 1, target_handle)
            self.assertLess(
                auth_indices[0],
                tracing_indices[0],
                f"{target_handle} must run forward_auth strictly before tracing inside route",
            )

    def test_home_otel_propagators_no_arbitrary_baggage(self):
        nix_text = "\n".join(
            line for line in HOME_NIX.read_text().splitlines() if not line.lstrip().startswith("#")
        )
        self.assertRegex(nix_text, r"caddyTracingEnabled\s*=\s*true;")
        prop_matches = re.findall(r'OTEL_PROPAGATORS\s*=\s*"([^"]+)"', nix_text)
        self.assertEqual(prop_matches, ["tracecontext"], f"unexpected OTEL_PROPAGATORS in {HOME_NIX}: {prop_matches}")

    def test_no_duplicate_or_nested_spans(self):
        for k, root in self.trees().items():
            if k[1] is False:
                continue
            names = spans(root)
            self.assertTrue(names, k)
            self.assertEqual(len(names), len(set(names)), (k, sorted(n for n in names if names.count(n) > 1)))
            for n in root.walk():
                if n.header and is_tracing(n):
                    self.assertEqual(len([c for c in n.parent.children if is_tracing(c)]), 1, (k, n.parent.header))
                    for a in list(n.ancestors())[1:]:
                        self.assertFalse(any(is_tracing(c) for c in a.children), (k, "nested", a.header))
                if n.header in ("handle @trace_exclude", "handle @public_tracing_exclude"):
                    self.assertFalse(any(is_tracing(d) for d in n.walk()), (k, n.header))

    def test_trace_exclude_matcher_defined_once_per_site(self):
        root = self.trees()["home", True]
        for site in root.children:
            if site.header.startswith("("):
                continue
            heads = [n.header for n in site.walk()]
            uses = any("@trace_exclude" in h and not h.startswith("import") for h in heads)
            imports = heads.count("import tracing_exclude_matcher")
            if uses or imports:
                self.assertEqual(imports, 1, site.header)
        root = self.trees()["public", True]
        for site in root.children:
            heads = [n.header for n in site.walk()]
            self.assertLessEqual(heads.count("import public_edge_tracing_matchers"), 1, site.header)

    def test_routes_preserved_between_modes(self):
        for kind in ("home", "public", "public-pqc"):
            off, on = parse(self.r[kind, False]), parse(self.r[kind, True])
            self.assertEqual(routes(off), routes(on), kind)
            self.assertEqual(
                [t.header for t in off.children if not t.header.startswith("(")],
                [t.header for t in on.children if not t.header.startswith("(")],
                kind,
            )
        # Host matchers, redirects, 404 guards and auth gates survive tracing.
        for kind in ("home", "public"):
            off, on = self.r[kind, False], self.r[kind, True]
            keep = ("@", "respond ", "redir ", "forward_auth", "crowdsec", "appsec", "bind ")
            pick = lambda t: {
                l.strip()
                for l in t.splitlines()
                if l.strip().startswith(keep)
                and not l.strip().startswith(("@trace_exclude ", "@public_tracing_exclude "))
            }
            self.assertEqual(pick(off), pick(on), kind)


if __name__ == "__main__":
    unittest.main(verbosity=2)
