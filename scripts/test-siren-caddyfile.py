#!/usr/bin/env python3
"""Check the siren.home.shdr.ch block stays read-only under stock Caddy.

The script renders the gateway template with the production renderer, extracts
every top-level snippet and the siren.home.shdr.ch block by brace matching, and
runs stock Caddy on loopback in front of an in-process stand-in file store. It
sends every request over a raw socket so no client normalizes the path.

The reject and escape negative controls always use the fixed vulnerable
revision 651a9a31cf5e10eab8b54a87c33a0f977e110d4c. The read comparison base
resolves from SIREN_READ_BASE_REF, else CI_MERGE_REQUEST_DIFF_BASE_SHA, else
origin/main. The script applies no reject or escape criterion to the read
base, and it applies no read criterion to the vulnerable revision.

SIREN_HEAD_CADDYFILE may name a replacement head template only for the
head-loses-protection simulation. That run must exit nonzero with the reject
and escape suites failed at head.

Needs git, caddy and python3 with jinja2 on PATH:
  sh scripts/ci-nix-run.sh python3 python3Packages.jinja2 python3Packages.markupsafe caddy -- \
    python3 scripts/test-siren-caddyfile.py
"""

import hashlib
import importlib.util
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
TEMPLATE_REL = "ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2"
TEMPLATE = REPO / TEMPLATE_REL
RENDERER = REPO / "nix/hosts/home-gateway-stack/render-caddyfile.py"
VULN_REF = "651a9a31cf5e10eab8b54a87c33a0f977e110d4c"
BUCKET = "/buckets/siren-web"

REJECT_METHODS = ["PUT", "POST", "PATCH", "DELETE", "OPTIONS", "TRACE", "CONNECT"]
VULN_MUST_REACH = ["PUT", "POST", "PATCH", "DELETE", "OPTIONS"]
REJECT_PATHS = ["/", "/assets/app.js", "/../secret"]
READ_PATHS = ["/", "/assets/app.1234.js?v=1", "/foo..bar.js", "/system"]
ESCAPE_PATHS = [
    "/../other",
    "/%2e%2e/secret",
    "/%2E%2e/secret",
    "/..%2fsecret",
    "/%2e%2e%2fsecret",
    "/%252e%252e/secret",
    "/..\\secret",
    "/..;/secret",
    "/foo/../bar",
    "/../siren-web/index.html",
]

VM_HOSTS = {
    "backup_stack": ("127.0.0.1", {"backrest": 9898}),
    "gitlab": ("127.0.0.1", {"gitlab_pages": 17670, "gitlab_registry": 5050}),
    "home_gateway_stack": (
        "127.0.0.1",
        {
            "caddy_iot": 8443,
            "caddy_public_tls": 9443,
            "oauth2_proxy": 4180,
            "rotating_proxy_metrics": 9101,
            "unifi_admin": 8444,
        },
    ),
    "iot_management_stack": (
        "127.0.0.1",
        {"home_assistant": 8123, "matter_server": 5580, "zwavejs": 8091},
    ),
    "keycloak": ("127.0.0.1", {"http": 8080}),
    "monitoring_stack": (
        "127.0.0.1",
        {
            "clickhouse": 8124,
            "fleet": 8412,
            "loki_push": 3100,
            "otel_grpc": 4317,
            "otel_http": 4318,
            "otel_metrics": 4319,
        },
    ),
    "notifications_stack": ("127.0.0.1", {"apprise": 8000, "ntfy": 2586}),
    "openbao": ("127.0.0.1", {"https": 8200}),
}
TURMERIC_APPS = [
    "orion",
    "cicada",
    "pharos",
    "deskplane",
    "helios",
    "assay",
    "meridian",
    "minos",
    "mnemo",
]

REPORT_LINES = []
REPORT_LOCK = threading.Lock()
CADDY_LOG_TAIL_LINES = 40
CADDY_LOG_TAIL_BYTES = 8192


def emit(line):
    with REPORT_LOCK:
        REPORT_LINES.append(line)
        print(line, flush=True)


def read_log_tail(
    path, max_lines=CADDY_LOG_TAIL_LINES, max_bytes=CADDY_LOG_TAIL_BYTES
):
    """Return a bounded UTF-8 tail of a variant Caddy log file."""
    if path is None or not path.exists():
        return "(no Caddy log file)"
    with path.open("rb") as handle:
        handle.seek(0, os.SEEK_END)
        size = handle.tell()
        start = max(0, size - max_bytes)
        handle.seek(start)
        data = handle.read()
    lines = data.decode("utf-8", "replace").splitlines()
    if start > 0 and len(lines) > 1:
        lines = lines[1:]
    if len(lines) > max_lines:
        lines = lines[-max_lines:]
    return "\n".join(lines) if lines else "(Caddy log is empty)"


def print_caddy_log_tail(label, path):
    name = path.name if path is not None else "none"
    print(f"--- CADDY LOG TAIL {label} ({name}) ---", flush=True)
    print(read_log_tail(path), flush=True)
    print(f"--- END CADDY LOG TAIL {label} ---", flush=True)


def run(*command, cwd=None, env=None, timeout=60):
    done = subprocess.run(
        command, cwd=cwd, env=env, capture_output=True, timeout=timeout
    )
    if done.returncode != 0:
        raise AssertionError(
            f"{command[0]} failed ({done.returncode}): "
            f"{done.stderr.decode('utf-8', 'replace')}"
        )
    return done.stdout


def git_text(*args):
    return run("git", *args, cwd=REPO).decode("utf-8").strip()


def free_port():
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def renderer_env():
    """The environment in which `python3` can run the production renderer.

    `nix shell`, which the CI command uses, puts packages on PATH but does
    not add python3Packages.* to the python3 import path. This points
    PYTHONPATH at the store copies of jinja2 and markupsafe that match the
    running interpreter. A dev shell that already imports jinja2 is used
    as is.
    """
    env = dict(os.environ)
    version = f"{sys.version_info.major}.{sys.version_info.minor}"
    if importlib.util.find_spec("jinja2") is None:
        store = Path(sys.base_prefix).parent
        roots = [
            str(found)
            for package in ("jinja2", "markupsafe")
            for found in sorted(
                store.glob(f"*-python{version}-{package}-*/lib/python{version}/site-packages")
            )[-1:]
        ]
        env["PYTHONPATH"] = os.pathsep.join(roots)
    run("python3", "-c", "import jinja2", env=env)
    return env


def build_vars(tracing, filer_port):
    vm = {}
    for name, (ip, ports) in VM_HOSTS.items():
        vm[name] = {"ip": ip, "ports": ports}
    vm["adguard_secondary"] = {"vip": "127.0.0.1"}
    vm["seaweedfs"] = {
        "ip": "127.0.0.1",
        "ports": {"filer": filer_port, "master": 9333, "s3": 8333},
    }
    return {
        "vm": vm,
        "caddy_lan_ip": "127.0.0.1",
        "caddy_tracing_enabled": tracing,
        "tf_outputs": {
            "home_gateway_tailscale_ip": {"value": "127.0.0.2"},
            "cloudflare_caddy_home_token": {"value": "dummy"},
        },
        "secrets": {
            "turmeric": {
                "edge": {
                    app: {"project": "dummy", "credential": "dummy"}
                    for app in TURMERIC_APPS
                }
            }
        },
    }


def match_block(text, open_index):
    depth = 0
    index = open_index
    quote = None
    while index < len(text):
        char = text[index]
        if quote:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
            index += 1
            continue
        if char in ('"', "`"):
            quote = char
            index += 1
            continue
        if char == "#":
            newline = text.find("\n", index)
            index = len(text) if newline == -1 else newline + 1
            continue
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    raise AssertionError("unbalanced braces in rendered Caddyfile")


def extract_blocks(rendered):
    snippets = []
    for found in re.finditer(r"^\(\w+\)[ \t]*\{", rendered, re.M):
        brace = rendered.index("{", found.start())
        end = match_block(rendered, brace)
        snippets.append(rendered[found.start() : end + 1])
    found = re.search(r"^siren\.home\.shdr\.ch[ \t]*\{", rendered, re.M)
    if not found:
        raise AssertionError("no siren.home.shdr.ch block in rendered Caddyfile")
    brace = rendered.index("{", found.start())
    end = match_block(rendered, brace)
    return snippets, rendered[found.start() : end + 1]


def resolve_path(raw_path):
    path = raw_path.split("?", 1)[0].split("#", 1)[0]
    for _ in range(5):
        decoded = urllib.parse.unquote(path)
        if decoded == path:
            break
        path = decoded
    path = path.replace("\\", "/")
    parts = []
    for part in path.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            if parts:
                parts.pop()
            continue
        parts.append(part)
    return "/" + "/".join(parts)


def inside_bucket(resolved):
    return resolved == BUCKET or resolved.startswith(BUCKET + "/")


def socket_table_entries(port):
    entries = []
    listen_state = "0A"
    for path, family in (("/proc/net/tcp", socket.AF_INET), ("/proc/net/tcp6", socket.AF_INET6)):
        try:
            lines = Path(path).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) < 4 or fields[3] != listen_state:
                continue
            local = fields[1]
            hex_ip, _, hex_port = local.rpartition(":")
            if int(hex_port, 16) != port:
                continue
            packed = bytes.fromhex(hex_ip)
            words = [packed[i : i + 4][::-1] for i in range(0, len(packed), 4)]
            addr = socket.inet_ntop(family, b"".join(words))
            entries.append(addr)
    return entries


def is_loopback(addr):
    try:
        return ipaddress.ip_address(addr).is_loopback
    except ValueError:
        return False


def nonloopback_local_ipv4():
    candidates = []
    try:
        infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
        candidates.extend(info[4][0] for info in infos)
    except OSError:
        pass
    # A UDP connect sends no packet. It only selects the source address.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        try:
            sock.connect(("192.0.2.1", 9))
            candidates.append(sock.getsockname()[0])
        except OSError:
            pass
    for addr in candidates:
        if not is_loopback(addr) and addr != "0.0.0.0":
            return addr
    return None


class StandinHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    requests = []
    lock = threading.Lock()

    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            pass  # Caddy drops its idle upstream connection when it stops.

    def _serve(self):
        parts = self.raw_requestline.split()
        raw = parts[1].decode("latin-1") if len(parts) > 1 else self.path
        with self.lock:
            StandinHandler.requests.append((self.command, raw))
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        if raw == "/buckets/siren-web/system":
            body, code = b"NOT FOUND", 404
        elif raw == "/buckets/siren-web/index.html":
            body, code = b"INDEX", 200
        else:
            body, code = ("MARKER:" + raw).encode(), 200
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    do_GET = _serve
    do_HEAD = _serve
    do_PUT = _serve
    do_POST = _serve
    do_PATCH = _serve
    do_DELETE = _serve
    do_OPTIONS = _serve
    do_TRACE = _serve
    do_CONNECT = _serve

    def log_message(self, *args):
        pass


def standin_since(index):
    with StandinHandler.lock:
        return list(StandinHandler.requests[index:])


def standin_index():
    with StandinHandler.lock:
        return len(StandinHandler.requests)


def raw_request(port, request_line, host="127.0.0.1"):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
            sock.sendall(
                f"{request_line}\r\nHost: {host}\r\nConnection: close\r\n\r\n".encode(
                    "latin-1"
                )
            )
            data = b""
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
    except OSError as error:
        return 0, {}, f"ERROR:{type(error).__name__}"
    text = data.decode("latin-1")
    head, separator, body = text.partition("\r\n\r\n")
    if not separator:
        head, _, body = text.partition("\n\n")
    bits = head.split()
    status = 0
    if len(bits) > 1 and bits[1].isdigit():
        status = int(bits[1])
    headers = {}
    for line in head.splitlines()[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            headers[name.strip().lower()] = value.strip()
    if headers.get("transfer-encoding", "").lower() == "chunked":
        body = dechunk(body)
    return status, headers, body


def dechunk(body):
    out = []
    rest = body
    while rest:
        line, _, rest = rest.partition("\r\n")
        try:
            size = int(line.strip().split(";")[0], 16)
        except ValueError:
            break
        if size == 0:
            break
        out.append(rest[:size])
        rest = rest[size + 2 :]
    return "".join(out)


class VariantRun:
    """One Caddy run for one template revision set and one tracing value."""

    def __init__(self, sides, tracing, port, log_path=None):
        self.sides = sides
        self.tracing = tracing
        self.port = port
        self.log_path = log_path
        self.label = f"{'+'.join(sides)} tracing-{'on' if tracing else 'off'}"
        self.reject = {}
        self.read = {}
        self.escape = {}
        self.loopback_failures = []


class SirenCaddyfile(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        missing = [tool for tool in ("git", "caddy", "python3") if not shutil.which(tool)]
        if missing:
            raise AssertionError(f"required tools not on PATH: {', '.join(missing)}")

        cls.workdir = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.workdir.cleanup)
        work = Path(cls.workdir.name)

        cls.head_sha = git_text("rev-parse", "HEAD")
        cls.vuln_sha = git_text("rev-parse", VULN_REF + "^{commit}")
        read_value = os.environ.get("SIREN_READ_BASE_REF")
        read_source = "SIREN_READ_BASE_REF"
        if not read_value:
            read_value = os.environ.get("CI_MERGE_REQUEST_DIFF_BASE_SHA")
            read_source = "CI_MERGE_REQUEST_DIFF_BASE_SHA"
        if not read_value:
            read_value = "origin/main"
            read_source = "origin/main"
        cls.read_ref_value = read_value
        cls.read_ref_source = read_source
        cls.read_sha = git_text("rev-parse", read_value + "^{commit}")

        try:
            caddy_version = run("caddy", "version").decode("utf-8", "replace").strip()
        except (AssertionError, OSError) as error:
            raise AssertionError(f"caddy version failed: {error}")
        cls.caddy_version = caddy_version.splitlines()[0] if caddy_version else "unknown"

        head_override = os.environ.get("SIREN_HEAD_CADDYFILE")
        if head_override:
            head_text = Path(head_override).read_text()
            cls.head_template_source = head_override
        else:
            head_text = TEMPLATE.read_text()
            cls.head_template_source = "working-tree"
        vuln_text = run("git", "show", f"{VULN_REF}:{TEMPLATE_REL}", cwd=REPO).decode("utf-8")
        read_text = run(
            "git", "show", f"{cls.read_sha}:{TEMPLATE_REL}", cwd=REPO
        ).decode("utf-8")

        def digest(text):
            return hashlib.sha256(text.encode()).hexdigest()

        head_sha256 = digest(head_text)
        vuln_sha256 = digest(vuln_text)
        read_sha256 = digest(read_text)

        emit(f"CADDY_VERSION {cls.caddy_version}")
        emit(f"HEAD_SHA {cls.head_sha}")
        emit(f"VULN_REF {VULN_REF}")
        emit(f"READ_BASE_REF {read_value} {cls.read_sha} source={read_source}")
        emit(f"CADDYFILE_SHA256 {head_sha256}")
        emit(f"VULN_CADDYFILE_SHA256 {vuln_sha256}")
        emit(f"READ_BASE_CADDYFILE_SHA256 {read_sha256}")
        if head_override:
            emit(f"HEAD_TEMPLATE_SOURCE {head_override}")

        groups = {}
        texts = {}
        for side, text, sha in (
            ("vuln", vuln_text, vuln_sha256),
            ("read-base", read_text, read_sha256),
            ("head", head_text, head_sha256),
        ):
            groups.setdefault(sha, []).append(side)
            texts[sha] = text

        render_env = renderer_env()

        cls.standin_port = free_port()
        cls.standin = ThreadingHTTPServer(("127.0.0.1", cls.standin_port), StandinHandler)
        cls.addClassCleanup(cls.standin.server_close)
        cls.addClassCleanup(cls.standin.shutdown)
        thread = threading.Thread(target=cls.standin.serve_forever, daemon=True)
        thread.start()

        cls.runs = []
        cls.setup_errors = []
        for sha, sides in groups.items():
            label = "+".join(sides)
            template_file = work / f"template-{sha[:12]}.j2"
            template_file.write_text(texts[sha])
            for tracing in (True, False):
                variant = "on" if tracing else "off"
                run_label = f"{label} tracing-{variant}"
                try:
                    variant_run = cls._run_variant(
                        run_label, sides, tracing, template_file, work, render_env
                    )
                except AssertionError as error:
                    cls.setup_errors.append(f"{run_label}: {error}")
                    emit(f"CASE {run_label} setup result=FAIL detail={error}")
                    continue
                cls.runs.append(variant_run)

    @classmethod
    def _run_variant(cls, label, sides, tracing, template_file, work, render_env):
        tag = re.sub(r"[^A-Za-z0-9]+", "-", label)
        vars_file = work / f"vars-{tag}.json"
        rendered_file = work / f"rendered-{tag}.caddy"
        vars_file.write_text(json.dumps(build_vars(tracing, cls.standin_port)))
        try:
            run(
                "python3",
                str(RENDERER),
                str(template_file),
                str(vars_file),
                str(rendered_file),
                env=render_env,
            )
        except AssertionError as error:
            raise AssertionError(
                f"{error}\nIf the template has a new variable, add a dummy value "
                "for it to build_vars in this script."
            )
        rendered = rendered_file.read_text()
        snippets, siren = extract_blocks(rendered)

        port = free_port()
        site = f"http://127.0.0.1:{port}"
        first_line, separator, rest = siren.partition("\n")
        if "siren.home.shdr.ch" not in first_line:
            raise AssertionError(f"unexpected siren site line: {first_line}")
        siren_test = first_line.replace("siren.home.shdr.ch", site, 1) + separator + rest

        emit(f'SUBSTITUTION {label} global-block "{{ admin off; auto_https off; default_bind 127.0.0.1 }}"')
        emit(f"SUBSTITUTION {label} site-address siren.home.shdr.ch -> {site}")

        joined = "\n\n".join(snippets) + "\n\n" + siren_test
        for found in sorted(set(re.findall(r"\{\$([A-Z0-9_]+)\}", joined))):
            emit(f'SUBSTITUTION {label} env-placeholder {found}="dummy"')
        log_path_found = re.search(r"output\s+file\s+(\S+)", joined)
        if log_path_found:
            temp_log = str(work / f"caddy-log-{tag}.log")
            joined = re.sub(
                r"(output\s+file\s+)\S+", rf"\g<1>{temp_log}", joined, count=1
            )
            emit(f"SUBSTITUTION {label} log-path {log_path_found.group(1)} -> {temp_log}")

        test_file = work / f"Caddyfile-{tag}"
        test_file.write_text(
            "{\n  admin off\n  auto_https off\n  default_bind 127.0.0.1\n}\n\n"
            + joined
            + "\n"
        )

        env = dict(os.environ)
        env["XDG_DATA_HOME"] = str(work / "xdg-data")
        env["XDG_CONFIG_HOME"] = str(work / "xdg-config")
        env["HOME"] = str(work)
        for found in set(re.findall(r"\{\$([A-Z0-9_]+)\}", joined)):
            env[found] = "dummy"

        adapted_text = run(
            "caddy",
            "adapt",
            "--config",
            str(test_file),
            "--adapter",
            "caddyfile",
            "--pretty",
            env=env,
        ).decode("utf-8")
        adapted = json.loads(adapted_text)
        run(
            "caddy",
            "validate",
            "--config",
            str(test_file),
            "--adapter",
            "caddyfile",
            env=env,
        )

        span_present = "home_edge_siren" in adapted_text
        expected_span = tracing
        span_ok = span_present == expected_span
        emit(
            f"CASE {label} config span-home_edge_siren present={span_present} "
            f"expected={expected_span} result={'PASS' if span_ok else 'FAIL'}"
        )
        if not span_ok:
            raise AssertionError(
                f"home_edge_siren span present={span_present} with tracing={tracing}"
            )

        servers = adapted.get("apps", {}).get("http", {}).get("servers", {})
        listens = [item for server in servers.values() for item in server.get("listen", [])]
        listen_ok = listens == [f"127.0.0.1:{port}"]
        emit(
            f"CASE {label} adapted-listen listen={','.join(listens)} "
            f"result={'PASS' if listen_ok else 'FAIL'}"
        )
        if not listen_ok:
            raise AssertionError(f"adapted listen addresses are {listens}")

        log_path = work / f"caddy-output-{tag}.log"
        result = VariantRun(sides, tracing, port, log_path)
        run_error = None
        with log_path.open("wb") as log_file:
            proc = subprocess.Popen(
                ["caddy", "run", "--config", str(test_file), "--adapter", "caddyfile"],
                env=env,
                stdout=log_file,
                stderr=subprocess.STDOUT,
            )
            try:
                cls._wait_ready(port, proc)
                cls._collect_cases(result)
                if "head" in sides:
                    cls._loopback_cases(result)
            except BaseException as error:
                run_error = error
            finally:
                if proc.poll() is None:
                    proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=10)
        if run_error is not None:
            print_caddy_log_tail(label, log_path)
            raise run_error
        return result

    @classmethod
    def _wait_ready(cls, port, proc):
        deadline = time.time() + 15
        while time.time() < deadline:
            if proc.poll() is not None:
                break
            try:
                status, _, _ = raw_request(port, "GET / HTTP/1.1")
            except OSError:
                status = 0
            if status:
                return
            time.sleep(0.1)
        raise AssertionError(f"caddy did not become ready on port {port}")

    @classmethod
    def _collect_cases(cls, result):
        for method in REJECT_METHODS:
            for path in REJECT_PATHS:
                index = standin_index()
                status, headers, _ = raw_request(
                    result.port, f"{method} {path} HTTP/1.1"
                )
                seen = standin_since(index)
                result.reject[(method, path)] = (status, headers, seen)
                emit(
                    f"CASE {result.label} reject {method} {path} status={status} "
                    f"allow={headers.get('allow', '-')} standin_new={len(seen)}"
                )
        for method in ("GET", "HEAD"):
            for path in READ_PATHS:
                index = standin_index()
                status, _, body = raw_request(result.port, f"{method} {path} HTTP/1.1")
                seen = standin_since(index)
                result.read[(method, path)] = (status, seen, body)
                emit(
                    f"CASE {result.label} read {method} {path} status={status} "
                    f"standin={seen} body={body[:60]!r}"
                )
        for method in ("GET", "HEAD"):
            for path in ESCAPE_PATHS:
                index = standin_index()
                status, _, _ = raw_request(result.port, f"{method} {path} HTTP/1.1")
                seen = standin_since(index)
                result.escape[(method, path)] = (status, seen)
                emit(
                    f"CASE {result.label} escape {method} {path} status={status} standin={seen}"
                )
        index = standin_index()
        absolute = f"GET http://127.0.0.1:{result.port}/../other HTTP/1.1"
        status, _, _ = raw_request(result.port, absolute)
        seen = standin_since(index)
        result.escape[("GET", "ABSOLUTE:/../other")] = (status, seen)
        emit(
            f"CASE {result.label} escape GET ABSOLUTE:/../other status={status} standin={seen}"
        )

    @classmethod
    def _loopback_cases(cls, result):
        label = result.label
        for name, port in (("caddy", result.port), ("standin", cls.standin_port)):
            entries = socket_table_entries(port)
            only_loopback = bool(entries) and all(is_loopback(item) for item in entries)
            outcome = "PASS" if only_loopback else "FAIL"
            emit(
                f"CASE {label} loopback socket-{name} port={port} "
                f"entries={','.join(entries) or '-'} result={outcome}"
            )
            if not only_loopback:
                result.loopback_failures.append(f"{name} listens on {entries}")
        probe_addr = nonloopback_local_ipv4()
        if probe_addr is None:
            emit(f"CASE {label} loopback nonloopback-probe SKIP-NO-NONLOOPBACK-ADDR")
            return
        index = standin_index()
        refused = False
        try:
            sock = socket.create_connection((probe_addr, result.port), timeout=2)
            sock.close()
        except OSError:
            refused = True
        seen = standin_since(index)
        passed = refused and not seen
        emit(
            f"CASE {label} loopback nonloopback-probe addr={probe_addr}:{result.port} "
            f"refused={refused} standin_new={len(seen)} result={'PASS' if passed else 'FAIL'}"
        )
        if not passed:
            result.loopback_failures.append(f"{probe_addr} was not refused, stand-in saw {seen}")

    def find_run(self, side, tracing):
        for variant_run in self.runs:
            if side in variant_run.sides and variant_run.tracing == tracing:
                return variant_run
        return None

    def variants(self, side, failures):
        """The runs for one side. A missing run is a failure, never a skip."""
        for tracing in (True, False):
            name = "on" if tracing else "off"
            variant_run = self.find_run(side, tracing)
            if variant_run is None:
                failures.append(f"no {side} run for tracing-{name}")
            else:
                yield name, variant_run

    def finish_suite(self, suite, failures, failed_runs=()):
        emit(f"SUITE {suite} {'FAIL' if failures else 'PASS'}")
        if failures:
            seen = set()
            for variant_run in failed_runs:
                if variant_run is None or variant_run.log_path in seen:
                    continue
                seen.add(variant_run.log_path)
                print_caddy_log_tail(variant_run.label, variant_run.log_path)
            self.fail(f"{suite} suite failed: " + "; ".join(failures))

    def test_config_suite(self):
        failures = list(self.setup_errors)
        for side in ("vuln", "read-base", "head"):
            list(self.variants(side, failures))
        self.finish_suite("config", failures)

    def test_reject_suite(self):
        failures = []
        failed_runs = []
        for name, head in self.variants("head", failures):
            for (method, path), (status, headers, seen) in head.reject.items():
                if status != 405 or headers.get("allow") != "GET, HEAD" or seen:
                    failures.append(
                        f"head tracing-{name} {method} {path}: status={status} "
                        f"allow={headers.get('allow')} standin={seen}"
                    )
                    failed_runs.append(head)
        for name, vuln in self.variants("vuln", failures):
            for method in VULN_MUST_REACH:
                for path in REJECT_PATHS:
                    if not vuln.reject[(method, path)][2]:
                        failures.append(
                            f"vuln tracing-{name} {method} {path} never reached the stand-in"
                        )
                        failed_runs.append(vuln)
        self.finish_suite("reject", failures, failed_runs)

    def test_read_suite(self):
        failures = []
        failed_runs = []
        for name, head in self.variants("head", failures):
            base = self.find_run("read-base", head.tracing)
            if base is None:
                failures.append(f"no read-base run for tracing-{name}")
                failed_runs.append(head)
                continue
            for case, (status, seen, _) in head.read.items():
                base_status, base_seen, _ = base.read[case]
                if not seen or (status, seen) != (base_status, base_seen):
                    failures.append(
                        f"tracing-{name} {' '.join(case)}: head ({status}, {seen}) "
                        f"!= read-base ({base_status}, {base_seen})"
                    )
                    failed_runs.extend((head, base))
            _, seen, _ = head.read[("GET", "/")]
            if seen != [("GET", "/buckets/siren-web/index.html")]:
                failures.append(f"head tracing-{name} GET / stand-in saw {seen}")
                failed_runs.append(head)
            status, seen, body = head.read[("GET", "/system")]
            fallback = [
                ("GET", "/buckets/siren-web/system"),
                ("GET", "/buckets/siren-web/index.html"),
            ]
            if (status, seen, body) != (200, fallback, "INDEX"):
                failures.append(
                    f"head tracing-{name} GET /system status={status} "
                    f"body={body!r} stand-in saw {seen}"
                )
                failed_runs.append(head)
        self.finish_suite("read", failures, failed_runs)

    def test_escape_suite(self):
        failures = []
        failed_runs = []
        for name, head in self.variants("head", failures):
            for (method, path), (status, seen) in head.escape.items():
                if not status:
                    failures.append(f"head tracing-{name} {method} {path} got no answer")
                    failed_runs.append(head)
                for _, raw in seen:
                    if not inside_bucket(resolve_path(raw)):
                        failures.append(
                            f"head tracing-{name} {method} {path} reached "
                            f"{raw} which resolves to {resolve_path(raw)}"
                        )
                        failed_runs.append(head)
        for name, vuln in self.variants("vuln", failures):
            if all(
                inside_bucket(resolve_path(raw))
                for _, seen in vuln.escape.values()
                for _, raw in seen
            ):
                failures.append(f"vuln tracing-{name} broke no escape oracle case")
                failed_runs.append(vuln)
        self.finish_suite("escape", failures, failed_runs)

    def test_loopback_suite(self):
        failures = []
        failed_runs = []
        for name, head in self.variants("head", failures):
            if head.loopback_failures:
                failed_runs.append(head)
            failures.extend(
                f"head tracing-{name} {item}" for item in head.loopback_failures
            )
        self.finish_suite("loopback", failures, failed_runs)


def write_report():
    target = os.environ.get("SIREN_REPORT_FILE")
    if not target:
        return
    path = Path(target)
    if not path.is_absolute():
        path = REPO / path
    path.parent.mkdir(parents=True, exist_ok=True)
    with REPORT_LOCK:
        path.write_text("\n".join(REPORT_LINES) + "\n")


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SirenCaddyfile)
    result = unittest.TextTestRunner(verbosity=0).run(suite)
    emit(f"RESULT {'PASS' if result.wasSuccessful() else 'FAIL'}")
    write_report()
    sys.exit(0 if result.wasSuccessful() else 1)
