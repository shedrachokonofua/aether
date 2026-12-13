#!/usr/bin/env python3
"""Offline regression test for Caddy tracing in the home and public templates.

Render with synthetic variables in both tracing modes. Check upstream
routes, span placement and context handling. Use Caddy validation and
request replay separately to verify actual runtime behavior.
"""

import json
import runpy
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RENDERER = ROOT / "nix/hosts/home-gateway-stack/render-caddyfile.py"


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
    return [c.header.split()[1] for n in root.walk() if n.header and n.header.startswith("tracing") for c in n.children if c.header.startswith("span ")]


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
                text = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
                for word in ("tracing", "trace_exclude", "span ", "public_edge_strip"):
                    self.assertNotIn(word, text, (k, word))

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
        required = ["Traceparent", "Tracestate", "Baggage"]
        for key in (("public", True), ("public-pqc", True)):
            root = self.trees()[key]
            snip = [t for t in root.children if t.header == "(public_edge_strip_trace_headers)"]
            self.assertEqual(len(snip), 1, key)
            stripped = {c.header.split()[1] for c in snip[0].children if c.header.startswith("request_header -")}
            for h in required:
                self.assertIn("-" + h, stripped, key)
            for site in root.children:
                if site.header.startswith("("):
                    continue
                for route in (n for n in site.walk() if n.header == "route"):
                    heads = [c.header for c in route.children]
                    if "import public_edge_strip_trace_headers" not in heads:
                        continue
                    strip = heads.index("import public_edge_strip_trace_headers")
                    for i, c in enumerate(route.children):
                        if any(is_tracing(n) or n.header.startswith("reverse_proxy") for n in c.walk()):
                            self.assertGreater(i, strip, (key, site.header, c.header))
            # every site that traces or proxies upstream goes through the strip
            for site in root.children:
                if site.header.startswith("(") or site.header == "{":
                    continue
                text = "\n".join(n.header for n in site.walk())
                if "reverse_proxy" in text:
                    self.assertTrue(
                        "import public_edge_strip_trace_headers" in text or "import cloudflare_proxied_route" in text,
                        (key, site.header),
                    )
            proxied = [t for t in root.children if t.header == "(cloudflare_proxied_route)"][0]
            self.assertIn("import public_edge_strip_trace_headers", {c.header for n in proxied.walk() for c in n.children})

    def test_home_keeps_inbound_context(self):
        self.assertNotIn("request_header -Traceparent", self.r["home", True])
        self.assertNotIn("public_edge_strip_trace_headers", self.r["home", True])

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
            pick = lambda t: {l.strip() for l in t.splitlines() if l.strip().startswith(keep) and not l.strip().startswith(("@trace_exclude ", "@public_tracing_exclude "))}
            self.assertEqual(pick(off), pick(on), kind)


if __name__ == "__main__":
    unittest.main(verbosity=2)
