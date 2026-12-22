#!/usr/bin/env python3
"""Measure Matrix HTTP requests sent by apprise-api 2.2.0 (Apprise 2.3.0).

Reads the real URL lines and container environment variables from
nix/hosts/notifications-stack/default.nix, rewrites only the five allowed
Matrix test fields (host, port, dummy user, dummy password, verify=no),
and sends four 4000-byte ASCII notifications through the real apprise-api
WSGI app (gunicorn, single worker) to a TLS-only localhost fake Matrix server
with the pinned 404 / 0-byte /.well-known/matrix/client discovery response.

Never contacts any live service and never prints credentials or tokens.

Note: AGENTS.md rule 8 forbids Python tests for IaC files. This single
measurement script is an explicit owner-approved exception for intent 160.
"""

from __future__ import annotations

import http.client
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
NIX_FILE = REPO_ROOT / "nix/hosts/notifications-stack/default.nix"
VM_YAML = REPO_ROOT / "config/vm.yml"

EXPECTED_APPRISE_VERSION = "2.3.0"
EXPECTED_CTO = 4.0
EXPECTED_RTO = 10.0
EXPECTED_MATRIX_TARGET = "#alerts"
EXPECTED_NTFY_TARGETS = ("alerts", "system", "security")
EXPECTED_ENV = {
    "APPRISE_STATEFUL_MODE": "simple",
    "APPRISE_CONFIG_LOCK": "no",
    "APPRISE_RECURSION_DEPTH": "1",
    "APPRISE_ATTACH_SIZE": "10485760",
    "APPRISE_BODY_SIZE": "65536",
}
EXPECTED_DISCOVERY_PATH = "/.well-known/matrix/client"
EXPECTED_DISCOVERY_STATUS = 404
EXPECTED_DISCOVERY_BYTES = 0
SYNAPSE_VISIBLE_PREFIXES = ("/_matrix", "/_synapse/client")
MESSAGE_BODY_BYTES = 4000
DUMMY_USER = "dummybot"
DUMMY_PASSWORD = "dummypassword"
DUMMY_NTFY_TOKEN = "dummy-ntfy-token"
DUMMY_EMAIL = "dummy@example.invalid"
DUMMY_ROOM_ID = "!alerts:127.0.0.1"
DUMMY_DEVICE_ID = "DUMMYDEVICE"

# Counts recorded from a real apprise-api 2.2.0 (Apprise 2.3.0) CI run
# (pipeline 28292, job 107613). The production alerts room is unencrypted,
# so only the unencrypted sequence has live Synapse evidence. Lead ruling
# 01MAF2KER4GKEPJSGWBRDNXVCG authorizes recording encrypted_first as 9/8.
EXPECTED_COUNTS = {
    "unencrypted_first": {"full": 6, "synapse_visible": 5},
    "unencrypted_next": {"full": 1, "synapse_visible": 1},
    "encrypted_first": {"full": 9, "synapse_visible": 8},
    "encrypted_next": {"full": 1, "synapse_visible": 1},
}

REQUIRED_FIRST_SEND_MARKERS = (
    "/.well-known/matrix/client",
    "/keys/upload",
    "m.room.encryption",
)

SECRET_QUERY_KEYS = re.compile(
    r"(?i)(access_token|token|password|passwd|auth|secret|key|sig|signature)=[^&]*"
)


@dataclass
class NixAppriseConfig:
    image: str
    environments: dict[str, str]
    urls: list[tuple[str, str]]  # (raw_nix_url, tag)


@dataclass
class RecordedRequest:
    method: str
    path: str
    status: int
    response_bytes: int
    peer_tls: bool
    tls_version: str
    tls_cipher: str
    elapsed_ms: int = 0

    @property
    def synapse_visible(self) -> bool:
        return any(self.path.startswith(prefix) for prefix in SYNAPSE_VISIBLE_PREFIXES)


@dataclass
class FakeMatrixState:
    room_mode: str = "unencrypted"
    lock: threading.Lock = field(default_factory=threading.Lock)
    requests: list[RecordedRequest] = field(default_factory=list)
    discovery_responses: list[tuple[int, int]] = field(default_factory=list)
    event_counter: int = 0
    tls_reject_verified: bool = False
    case_started_at: float = field(default_factory=time.monotonic)

    def reset_requests(self) -> None:
        with self.lock:
            self.requests.clear()
            self.discovery_responses.clear()
            self.case_started_at = time.monotonic()

    def snapshot(self) -> tuple[list[RecordedRequest], list[tuple[int, int]]]:
        with self.lock:
            return list(self.requests), list(self.discovery_responses)

    def next_event_id(self, prefix: str) -> str:
        with self.lock:
            self.event_counter += 1
            return f"${prefix}-{self.event_counter}"


def redact_text(text: str) -> str:
    redacted = SECRET_QUERY_KEYS.sub(r"\1=REDACTED", text)
    for secret in (DUMMY_PASSWORD, DUMMY_NTFY_TOKEN, "dummy-access-token"):
        redacted = redacted.replace(secret, "REDACTED")
    return redacted


def parse_vm_ports(vm_yaml_path: Path) -> dict[str, int]:
    text = vm_yaml_path.read_text(encoding="utf-8")
    in_section = False
    in_ports = False
    ports: dict[str, int] = {}
    for line in text.splitlines():
        if re.match(r"^notifications_stack:\s*$", line):
            in_section = True
            in_ports = False
            continue
        if in_section and re.match(r"^[a-zA-Z0-9_]+:\s*$", line):
            break
        if in_section and re.match(r"^\s{2}ports:\s*$", line):
            in_ports = True
            continue
        if in_ports:
            match = re.match(r"^\s{4}([a-zA-Z0-9_]+):\s*(\d+)\s*$", line)
            if match:
                ports[match.group(1)] = int(match.group(2))
            elif line.strip() and not line.strip().startswith("#"):
                in_ports = False
    for required in ("ntfy", "smtp", "apprise"):
        if required not in ports:
            raise ValueError(f"missing notifications_stack.ports.{required} in {vm_yaml_path}")
    return ports


def parse_nix_apprise_config(nix_path: Path) -> NixAppriseConfig:
    text = nix_path.read_text(encoding="utf-8")

    # Locate the quadlet apprise container block.
    container_match = re.search(
        r"virtualisation\.quadlet\.containers\.apprise\s*=\s*\{(?P<body>.*?)^\s{2}\};",
        text,
        re.DOTALL | re.MULTILINE,
    )
    if not container_match:
        raise ValueError(f"could not locate virtualisation.quadlet.containers.apprise in {nix_path}")
    container_body = container_match.group("body")

    image_match = re.search(r'image\s*=\s*"([^"]+)"\s*;', container_body)
    if not image_match:
        raise ValueError(f"could not locate apprise container image in {nix_path}")
    image = image_match.group(1)

    env_block_match = re.search(r"environments\s*=\s*\{(?P<envs>.*?)\};", container_body, re.DOTALL)
    if not env_block_match:
        raise ValueError(f"could not locate apprise container environments in {nix_path}")
    environments = dict(
        re.findall(r'^\s*([A-Z0-9_]+)\s*=\s*"([^"]*)"\s*;', env_block_match.group("envs"), re.MULTILINE)
    )

    # Locate templates."apprise.yml" contents and extract URL/tag pairs.
    template_match = re.search(
        r'templates\."apprise\.yml"\s*=\s*\{.*?contents\s*=\s*\'\'(?P<contents>.*?)\'\'\s*;',
        text,
        re.DOTALL,
    )
    if not template_match:
        raise ValueError(f'could not locate templates."apprise.yml" in {nix_path}')
    contents = template_match.group("contents")

    url_pattern = re.compile(
        r'^\s*-\s+"(?P<url>.+)":\s*\n\s*tag:\s*(?P<tag>\S+)\s*$',
        re.MULTILINE,
    )
    urls = [(m.group("url"), m.group("tag")) for m in url_pattern.finditer(contents)]
    if not urls:
        raise ValueError(f'found no URL entries in templates."apprise.yml" in {nix_path}')

    return NixAppriseConfig(image=image, environments=environments, urls=urls)


def substitute_nix_url(raw_url: str, ports: dict[str, int]) -> str:
    url = raw_url
    url = url.replace('${ntfySecret "ntfy_apprise_token"}', DUMMY_NTFY_TOKEN)
    url = url.replace('${secret "matrix_bot_user"}', DUMMY_USER)
    url = url.replace('${secret "matrix_bot_password"}', DUMMY_PASSWORD)
    url = url.replace('${secret "notification_email"}', DUMMY_EMAIL)
    url = url.replace("${toString ports.ntfy}", str(ports["ntfy"]))
    url = url.replace("${toString ports.smtp}", str(ports["smtp"]))
    if "${" in url:
        raise ValueError(f"unsubstituted Nix interpolation remains in URL scheme={url.split(':', 1)[0]}")
    return url


def validate_production_config(cfg: NixAppriseConfig, ports: dict[str, int]) -> tuple[list[tuple[str, str]], tuple[str, str]]:
    """Validate nix container env, image digest, and URL entries.

    Returns (ntfy_urls, matrix_url_entry) with dummy substituted values.
    """
    errors: list[str] = []

    for key, expected in EXPECTED_ENV.items():
        actual = cfg.environments.get(key)
        if actual != expected:
            errors.append(f"env {key}: expected {expected!r}, got {actual!r}")

    ci_job_image = os.environ.get("CI_JOB_IMAGE", "").strip()
    if ci_job_image:
        expected_digest = cfg.image.split("@", 1)[1] if "@" in cfg.image else ""
        if not expected_digest or expected_digest not in ci_job_image:
            errors.append(
                f"CI_JOB_IMAGE ({ci_job_image!r}) does not match pinned nix image digest ({cfg.image!r})"
            )

    ntfy_urls: list[tuple[str, str]] = []
    matrix_urls: list[tuple[str, str]] = []

    for raw_url, tag in cfg.urls:
        url = substitute_nix_url(raw_url, ports)
        parsed = urllib.parse.urlsplit(url)
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)

        if "cto" in query:
            errors.append(f"URL for tag={tag} unexpectedly sets cto={query['cto']!r}")

        if parsed.scheme == "ntfy":
            if query.get("auth") != ["token"]:
                errors.append(f"ntfy URL for tag={tag} missing auth=token")
            if query.get("rto") != ["10"]:
                errors.append(f"ntfy URL for tag={tag} expected rto=10, got {query.get('rto')!r}")
            ntfy_urls.append((url, tag))
        elif parsed.scheme == "matrix":
            errors.append(f"Matrix URL for tag={tag} uses plain matrix:// instead of matrixs://")
        elif parsed.scheme == "matrixs":
            if parsed.fragment:
                errors.append(
                    f"Matrix URL for tag={tag} has raw '#' fragment ({parsed.fragment!r}); use %23alerts"
                )
            if parsed.path != "/%23alerts":
                errors.append(f"Matrix URL for tag={tag} expected path /%23alerts, got {parsed.path!r}")
            if query.get("rto") != ["10"]:
                errors.append(f"Matrix URL for tag={tag} expected rto=10, got {query.get('rto')!r}")
            matrix_urls.append((url, tag))
        elif parsed.scheme == "mailto":
            continue
        else:
            errors.append(f"unexpected URL scheme {parsed.scheme!r} for tag={tag}")

    if len(ntfy_urls) != 3:
        errors.append(f"expected 3 ntfy URLs, found {len(ntfy_urls)}")
    if len(matrix_urls) != 1:
        errors.append(f"expected exactly 1 matrixs:// URL, found {len(matrix_urls)}")

    if errors:
        raise ValueError("configuration validation failed:\n  - " + "\n  - ".join(errors))

    return ntfy_urls, matrix_urls[0]


def rewrite_matrix_url_for_local_tls(prod_matrix_url: str, tls_port: int) -> str:
    """Rewrite only host, port, dummy user, dummy password, and verify=no."""
    parsed = urllib.parse.urlsplit(prod_matrix_url)
    if parsed.scheme != "matrixs":
        raise ValueError(f"refusing non-matrixs URL scheme: {parsed.scheme!r}")
    if parsed.fragment:
        raise ValueError("refusing Matrix URL with raw '#' fragment")

    prod_query_pairs = urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
    if any(k.lower() == "verify" for k, _ in prod_query_pairs):
        raise ValueError("production Matrix URL already sets verify=")

    new_query = urllib.parse.urlencode(prod_query_pairs + [("verify", "no")])
    new_netloc = f"{DUMMY_USER}:{DUMMY_PASSWORD}@127.0.0.1:{tls_port}"
    rewritten = urllib.parse.urlunsplit(
        (parsed.scheme, new_netloc, parsed.path, new_query, parsed.fragment)
    )

    # Verify only the five allowed fields changed.
    reparsed = urllib.parse.urlsplit(rewritten)
    reparsed_pairs = [
        (k, v)
        for k, v in urllib.parse.parse_qsl(reparsed.query, keep_blank_values=True)
        if k != "verify"
    ]
    if reparsed.scheme != parsed.scheme or reparsed.scheme != "matrixs":
        raise ValueError("scheme changed during Matrix URL rewrite")
    if reparsed.path != parsed.path:
        raise ValueError(f"path changed during Matrix URL rewrite: {parsed.path!r} -> {reparsed.path!r}")
    if reparsed_pairs != prod_query_pairs:
        raise ValueError("query parameters other than verify=no changed during Matrix URL rewrite")
    if reparsed.fragment != parsed.fragment:
        raise ValueError("fragment changed during Matrix URL rewrite")
    if reparsed.hostname != "127.0.0.1" or reparsed.port != tls_port:
        raise ValueError("host/port rewrite did not target 127.0.0.1 TLS listener")

    return rewritten


def extract_plugin_timeouts(plugin: Any) -> tuple[float, float]:
    rt = getattr(plugin, "request_timeout", None)
    if isinstance(rt, tuple) and len(rt) == 2:
        return float(rt[0]), float(rt[1])
    cto = getattr(plugin, "socket_connect_timeout", None)
    rto = getattr(plugin, "socket_read_timeout", None)
    if cto is not None and rto is not None:
        return float(cto), float(rto)
    raise ValueError(f"could not read timeouts from plugin {type(plugin).__name__}")


def extract_plugin_targets(plugin: Any, scheme: str) -> list[str]:
    if scheme == "matrixs":
        rooms = getattr(plugin, "rooms", None)
        if rooms:
            return [str(r) for r in rooms]
    targets = getattr(plugin, "targets", None)
    if targets:
        return [str(t) for t in targets]
    topic = getattr(plugin, "topics", None)
    if topic:
        return [str(t) for t in topic]
    return []


def verify_apprise_destinations(
    ntfy_urls: list[tuple[str, str]],
    matrix_url: str,
    rewritten_matrix_url: str,
) -> None:
    import apprise

    version = apprise.__version__
    print(f"[apprise] version={version}")
    errors: list[str] = []
    if version != EXPECTED_APPRISE_VERSION:
        errors.append(f"expected apprise version {EXPECTED_APPRISE_VERSION}, got {version}")

    print("[destinations] checking four production-derived URLs (secrets redacted):")
    all_urls = ntfy_urls + [(matrix_url, "chat")]
    seen_ntfy_targets: list[str] = []

    for url, tag in all_urls:
        parsed = urllib.parse.urlsplit(url)
        ap = apprise.Apprise()
        added = ap.add(url)
        if not added or len(ap) != 1:
            errors.append(f"failed to parse {parsed.scheme} destination for tag={tag}")
            continue
        plugin = ap[0]
        cto, rto = extract_plugin_timeouts(plugin)
        targets = extract_plugin_targets(plugin, parsed.scheme)
        target_display = ",".join(targets) if targets else parsed.path
        print(
            f"  - tag={tag} scheme={parsed.scheme} cto={cto:g} rto={rto:g} target={target_display}"
        )
        if cto != EXPECTED_CTO:
            errors.append(f"tag={tag} expected cto={EXPECTED_CTO:g}, got {cto:g}")
        if rto != EXPECTED_RTO:
            errors.append(f"tag={tag} expected rto={EXPECTED_RTO:g}, got {rto:g}")
        if parsed.scheme == "matrixs":
            if EXPECTED_MATRIX_TARGET not in targets and all(
                not t.startswith(f"{EXPECTED_MATRIX_TARGET}:") for t in targets
            ):
                errors.append(
                    f"Matrix destination expected target {EXPECTED_MATRIX_TARGET}, got {targets!r}"
                )
        else:
            seen_ntfy_targets.extend(targets)

    for expected_topic in EXPECTED_NTFY_TARGETS:
        if expected_topic not in seen_ntfy_targets:
            errors.append(
                f"expected ntfy target {expected_topic!r}, saw {seen_ntfy_targets!r}"
            )

    # Confirm the rewritten local Matrix URL parses identically for timeouts and target.
    ap_local = apprise.Apprise()
    if not ap_local.add(rewritten_matrix_url) or len(ap_local) != 1:
        errors.append("failed to parse rewritten local matrixs:// URL")
    else:
        local_plugin = ap_local[0]
        cto, rto = extract_plugin_timeouts(local_plugin)
        targets = extract_plugin_targets(local_plugin, "matrixs")
        print(
            f"  - tag=chat(local-tls) scheme=matrixs cto={cto:g} rto={rto:g} "
            f"target={','.join(targets)} verify=no"
        )
        if cto != EXPECTED_CTO or rto != EXPECTED_RTO:
            errors.append(f"local matrixs URL timeouts mismatch: cto={cto:g} rto={rto:g}")
        if EXPECTED_MATRIX_TARGET not in targets and all(
            not t.startswith(f"{EXPECTED_MATRIX_TARGET}:") for t in targets
        ):
            errors.append(f"local matrixs URL target mismatch: {targets!r}")

    if errors:
        raise ValueError("destination check failed:\n  - " + "\n  - ".join(errors))


def generate_localhost_cert(cert_dir: Path) -> tuple[Path, Path]:
    """Generate a throwaway self-signed localhost TLS cert/key at runtime."""
    cert_path = cert_dir / "localhost.crt"
    key_path = cert_dir / "localhost.key"

    openssl = shutil.which("openssl")
    if openssl:
        cmd = [
            openssl,
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            str(key_path),
            "-out",
            str(cert_path),
            "-days",
            "1",
            "-subj",
            "/CN=127.0.0.1",
            "-addext",
            "subjectAltName=IP:127.0.0.1,DNS:localhost",
        ]
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
        if done.returncode == 0 and cert_path.is_file() and key_path.is_file():
            return cert_path, key_path

    # Fallback: use Python cryptography (bundled with Apprise for Matrix E2EE).
    import datetime
    import ipaddress

    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.x509.oid import NameOID

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "127.0.0.1")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=1))
        .add_extension(
            x509.SubjectAlternativeName(
                [x509.IPAddress(ipaddress.IPv4Address("127.0.0.1")), x509.DNSName("localhost")]
            ),
            critical=False,
        )
        .sign(key, hashes.SHA256())
    )
    key_path.write_bytes(
        key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.TraditionalOpenSSL,
            encryption_algorithm=serialization.NoEncryption(),
        )
    )
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    return cert_path, key_path


def make_handler(state: FakeMatrixState):
    class FakeMatrixHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            # Suppress default stderr HTTP logging; requests are logged explicitly.
            return

        def _read_body(self) -> bytes:
            length = int(self.headers.get("Content-Length", "0") or "0")
            if length <= 0:
                return b""
            return self.rfile.read(length)

        def _send_raw(self, status: int, body: bytes, content_type: str | None = None) -> None:
            peer_tls = isinstance(self.connection, ssl.SSLSocket)
            tls_version = self.connection.version() or "unknown" if peer_tls else "NONE"
            cipher_info = self.connection.cipher() if peer_tls else None
            tls_cipher = cipher_info[0] if cipher_info else "NONE"

            raw_path = urllib.parse.urlsplit(self.path).path
            self.send_response(status)
            if content_type is not None:
                self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if body:
                self.wfile.write(body)

            with state.lock:
                elapsed_ms = int((time.monotonic() - state.case_started_at) * 1000)
                state.requests.append(
                    RecordedRequest(
                        method=self.command,
                        path=raw_path,
                        status=status,
                        response_bytes=len(body),
                        peer_tls=peer_tls,
                        tls_version=tls_version,
                        tls_cipher=tls_cipher,
                        elapsed_ms=elapsed_ms,
                    )
                )
                if raw_path == EXPECTED_DISCOVERY_PATH:
                    state.discovery_responses.append((status, len(body)))

        def _send_json(self, status: int, payload: dict[str, Any]) -> None:
            body = json.dumps(payload).encode("utf-8")
            self._send_raw(status, body, content_type="application/json")

        def _handle(self) -> None:
            raw_body = self._read_body()
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            decoded_path = urllib.parse.unquote(path)

            if self.command == "GET" and path == EXPECTED_DISCOVERY_PATH:
                # Pinned live response from ClickStack Logs (service home-gateway-stack):
                # GET /.well-known/matrix/client -> HTTP 404, 0-byte body, no JSON.
                self._send_raw(EXPECTED_DISCOVERY_STATUS, b"", content_type=None)
                return

            if re.match(r"^/_matrix/client/(v3|r0)/register/?$", path):
                self._send_json(
                    403, {"errcode": "M_FORBIDDEN", "error": "Registration disabled"}
                )
                return

            if self.command == "GET" and path == "/_matrix/client/versions":
                self._send_json(
                    200,
                    {"versions": ["v1.1", "v1.2", "v1.3", "v1.4", "v1.5", "v1.6", "v1.7", "v1.8", "v1.9", "v1.10", "v1.11"]},
                )
                return

            if self.command == "POST" and re.match(r"^/_matrix/client/(v3|r0)/login/?$", path):
                device_id = DUMMY_DEVICE_ID
                try:
                    data = json.loads(raw_body.decode("utf-8")) if raw_body else {}
                    if isinstance(data, dict) and data.get("device_id"):
                        device_id = str(data["device_id"])
                except json.JSONDecodeError:
                    pass
                self._send_json(
                    200,
                    {
                        "user_id": f"@{DUMMY_USER}:127.0.0.1",
                        "access_token": "dummy-access-token",
                        "home_server": "127.0.0.1",
                        "device_id": device_id,
                    },
                )
                return

            if self.command == "POST" and re.match(r"^/_matrix/client/(v3|r0)/keys/upload/?$", path):
                self._send_json(200, {"one_time_key_counts": {"signed_curve25519": 50}})
                return

            if self.command == "POST" and re.match(r"^/_matrix/client/(v3|r0)/keys/query/?$", path):
                req_users: dict[str, Any] = {}
                try:
                    data = json.loads(raw_body.decode("utf-8")) if raw_body else {}
                    if isinstance(data, dict) and isinstance(data.get("device_keys"), dict):
                        req_users = {u: {} for u in data["device_keys"]}
                except json.JSONDecodeError:
                    pass
                self._send_json(200, {"device_keys": req_users, "failures": {}})
                return

            if self.command == "POST" and re.match(r"^/_matrix/client/(v3|r0)/keys/claim/?$", path):
                self._send_json(200, {"one_time_keys": {}, "failures": {}})
                return

            if self.command == "GET" and re.match(r"^/_matrix/client/(v3|r0)/directory/room/", decoded_path):
                self._send_json(200, {"room_id": DUMMY_ROOM_ID, "servers": ["127.0.0.1"]})
                return

            if self.command == "POST" and (
                re.match(r"^/_matrix/client/(v3|r0)/join/", decoded_path)
                or re.match(r"^/_matrix/client/(v3|r0)/rooms/[^/]+/join/?$", decoded_path)
            ):
                self._send_json(200, {"room_id": DUMMY_ROOM_ID})
                return

            if self.command == "GET" and re.match(
                r"^/_matrix/client/(v3|r0)/rooms/[^/]+/state/m\.room\.encryption/?$",
                decoded_path,
            ):
                if state.room_mode == "encrypted":
                    self._send_json(200, {"algorithm": "m.megolm.v1.aes-sha2"})
                else:
                    self._send_json(
                        404, {"errcode": "M_NOT_FOUND", "error": "Event not found."}
                    )
                return

            if self.command == "GET" and re.match(
                r"^/_matrix/client/(v3|r0)/rooms/[^/]+/joined_members/?$", decoded_path
            ):
                self._send_json(
                    200,
                    {"joined": {f"@{DUMMY_USER}:127.0.0.1": {"display_name": "Dummy Bot"}}},
                )
                return

            if self.command == "GET" and re.match(
                r"^/_matrix/client/(v3|r0)/rooms/[^/]+/members/?$", decoded_path
            ):
                self._send_json(
                    200,
                    {
                        "chunk": [
                            {
                                "type": "m.room.member",
                                "state_key": f"@{DUMMY_USER}:127.0.0.1",
                                "content": {"membership": "join", "displayname": "Dummy Bot"},
                            }
                        ]
                    },
                )
                return

            if self.command == "PUT" and re.match(r"^/_matrix/client/(v3|r0)/sendToDevice/", path):
                self._send_json(200, {})
                return

            if self.command == "PUT" and re.match(
                r"^/_matrix/client/(v3|r0)/rooms/[^/]+/send/m\.room\.message/[^/]+$",
                decoded_path,
            ):
                self._send_json(200, {"event_id": state.next_event_id("msg")})
                return

            if self.command == "PUT" and re.match(
                r"^/_matrix/client/(v3|r0)/rooms/[^/]+/send/m\.room\.encrypted/[^/]+$",
                decoded_path,
            ):
                self._send_json(200, {"event_id": state.next_event_id("enc")})
                return

            if self.command == "GET" and re.match(r"^/_matrix/client/(v3|r0)/account/whoami/?$", path):
                self._send_json(
                    200,
                    {"user_id": f"@{DUMMY_USER}:127.0.0.1", "device_id": DUMMY_DEVICE_ID},
                )
                return

            self._send_json(
                404,
                {
                    "errcode": "M_UNRECOGNIZED",
                    "error": f"Unrecognized request: {self.command} {path}",
                },
            )

        do_GET = _handle
        do_POST = _handle
        do_PUT = _handle

    return FakeMatrixHandler


class FakeMatrixServer:
    def __init__(self, cert_path: Path, key_path: Path) -> None:
        self.state = FakeMatrixState()
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(self.state))
        self.port = self.httpd.server_address[1]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(certfile=str(cert_path), keyfile=str(key_path))
        self.httpd.socket = ctx.wrap_socket(self.httpd.socket, server_side=True)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self) -> "FakeMatrixServer":
        self.thread.start()
        self._verify_tls_only_and_discovery()
        return self

    def __exit__(self, *_: Any) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)

    def _verify_tls_only_and_discovery(self) -> None:
        # 1. Confirm plain HTTP cannot talk to the TLS-only listener.
        plain_failed = False
        try:
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3)
            conn.request("GET", EXPECTED_DISCOVERY_PATH)
            conn.getresponse()
            conn.close()
        except (OSError, http.client.HTTPException):
            plain_failed = True
        if not plain_failed:
            raise RuntimeError("fake Matrix server accepted plain HTTP; must be TLS-only")
        self.state.tls_reject_verified = True

        # 2. Confirm pinned discovery response is HTTP 404 with 0-byte body over TLS.
        ctx = ssl._create_unverified_context()
        tls_conn = http.client.HTTPSConnection("127.0.0.1", self.port, timeout=3, context=ctx)
        tls_conn.request("GET", EXPECTED_DISCOVERY_PATH)
        resp = tls_conn.getresponse()
        body = resp.read()
        tls_conn.close()
        if resp.status != EXPECTED_DISCOVERY_STATUS or len(body) != EXPECTED_DISCOVERY_BYTES:
            raise RuntimeError(
                f"pinned discovery response mismatch: expected {EXPECTED_DISCOVERY_STATUS}/"
                f"{EXPECTED_DISCOVERY_BYTES}B, got {resp.status}/{len(body)}B"
            )
        self.state.reset_requests()
        print(
            f"[tls-server] listener=127.0.0.1:{self.port} tls_only=True "
            f"plain_http_rejected=True discovery_check={resp.status}/{len(body)}B"
        )


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def locate_apprise_api_app() -> tuple[Path, str]:
    candidates = [
        (Path("/opt/apprise/webapp"), "core.wsgi:application"),
        (Path("/opt/apprise/webapp"), "apprise_api.wsgi:application"),
        (Path("/opt/apprise"), "apprise_api.wsgi:application"),
    ]
    for app_dir, wsgi in candidates:
        mod_rel = wsgi.split(":", 1)[0].replace(".", "/") + ".py"
        if (app_dir / mod_rel).is_file():
            return app_dir, wsgi
    raise RuntimeError(
        "could not locate apprise-api WSGI module under /opt/apprise; "
        "this script must run inside the pinned caronc/apprise:2.2.0 image"
    )


class AppriseApiProcess:
    def __init__(self, work_dir: Path, matrix_url: str, prod_env: dict[str, str]) -> None:
        self.work_dir = work_dir
        self.matrix_url = matrix_url
        self.prod_env = prod_env
        self.port = pick_free_port()
        self.proc: subprocess.Popen[str] | None = None

    def __enter__(self) -> "AppriseApiProcess":
        gunicorn = shutil.which("gunicorn")
        if not gunicorn:
            raise RuntimeError("gunicorn not found on PATH; run inside caronc/apprise:2.2.0 image")
        app_dir, wsgi_app = locate_apprise_api_app()

        config_dir = self.work_dir / "config"
        attach_dir = self.work_dir / "attach"
        plugin_dir = self.work_dir / "plugin"
        home_dir = self.work_dir / "home"
        for d in (config_dir, attach_dir, plugin_dir, home_dir):
            d.mkdir(parents=True, exist_ok=True)

        apprise_yml = config_dir / "aether.yml"
        apprise_yml.write_text(
            f'version: 1\n\nurls:\n  - "{self.matrix_url}":\n      tag: chat\n',
            encoding="utf-8",
        )
        apprise_yml.chmod(0o444)

        env = os.environ.copy()
        env.update(self.prod_env)
        env["APPRISE_CONFIG_DIR"] = str(config_dir)
        env["APPRISE_ATTACH_DIR"] = str(attach_dir)
        env["APPRISE_PLUGIN_PATHS"] = str(plugin_dir)
        env["HOME"] = str(home_dir)
        env["XDG_CACHE_HOME"] = str(home_dir / ".cache")
        env["XDG_DATA_HOME"] = str(home_dir / ".local/share")
        env["PYTHONUNBUFFERED"] = "1"

        cmd = [
            gunicorn,
            "--chdir",
            str(app_dir),
            "--workers",
            "1",
            "--threads",
            "1",
            "--bind",
            f"127.0.0.1:{self.port}",
            "--timeout",
            "60",
            wsgi_app,
        ]
        self.proc = subprocess.Popen(
            cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self._wait_ready()
        return self

    def _wait_ready(self) -> None:
        deadline = time.monotonic() + 30.0
        url = f"http://127.0.0.1:{self.port}/status"
        while time.monotonic() < deadline:
            if self.proc and self.proc.poll() is not None:
                out, err = self.proc.communicate(timeout=5)
                raise RuntimeError(
                    f"gunicorn exited early ({self.proc.returncode}): {redact_text(out + err)}"
                )
            try:
                with urllib.request.urlopen(url, timeout=2) as resp:
                    if 200 <= resp.status < 300:
                        return
            except (OSError, urllib.error.URLError):
                time.sleep(0.2)
        raise RuntimeError(f"apprise-api did not become ready at {url} within 30s")

    def notify(self, title: str, body: str) -> tuple[int, str]:
        payload = json.dumps({"title": title, "body": body}).encode("utf-8")
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/notify/aether?tags=chat",
            data=payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                return resp.status, resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as err:
            return err.code, err.read().decode("utf-8", errors="replace")

    def read_logs(self) -> str:
        if not self.proc:
            return ""
        self.proc.terminate()
        try:
            out, err = self.proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            out, err = self.proc.communicate(timeout=5)
        self.proc = None
        return redact_text((out or "") + (err or ""))

    def __exit__(self, *_: Any) -> None:
        if not self.proc:
            return
        self.proc.terminate()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
        self.proc = None


def make_ascii_body(tag_index: int) -> str:
    prefix = f"apprise-matrix-measure-{tag_index:02d}-"
    body = prefix + ("A" * (MESSAGE_BODY_BYTES - len(prefix)))
    encoded = body.encode("ascii")
    if len(encoded) != MESSAGE_BODY_BYTES:
        raise AssertionError(f"message body must be {MESSAGE_BODY_BYTES} ASCII bytes, got {len(encoded)}")
    return body


def format_case_summary(
    case_name: str,
    http_status: int,
    requests: list[RecordedRequest],
) -> str:
    synapse_requests = [r for r in requests if r.synapse_visible]
    items = [
        f"{idx}:{r.method} {redact_text(r.path)} "
        f"[{r.status},{r.response_bytes}B,+{r.elapsed_ms}ms,"
        f"{'tls' if r.peer_tls else 'NO_TLS'}]"
        for idx, r in enumerate(requests, start=1)
    ]
    return (
        f"[summary] {case_name} http={http_status} "
        f"full={len(requests)} synapse={len(synapse_requests)}\n"
        + "\n".join(f"  {item}" for item in items)
    )


def evaluate_case(
    case_name: str,
    is_first: bool,
    is_encrypted: bool,
    http_status: int,
    http_body: str,
    requests: list[RecordedRequest],
    discovery_responses: list[tuple[int, int]],
) -> list[str]:
    errors: list[str] = []
    synapse_requests = [r for r in requests if r.synapse_visible]
    expected = EXPECTED_COUNTS[case_name]

    print(f"\n=== case: {case_name} ===")
    print(f"apprise_api_status={http_status} body_bytes={MESSAGE_BODY_BYTES}")
    print(f"full_count={len(requests)} synapse_visible_count={len(synapse_requests)}")
    for idx, req in enumerate(requests, start=1):
        print(
            f"  {idx}. {req.method} {redact_text(req.path)} "
            f"status={req.status} resp_bytes={req.response_bytes} elapsed_ms={req.elapsed_ms} "
            f"peer_tls={req.peer_tls} tls={req.tls_version} cipher={req.tls_cipher} "
            f"synapse_visible={req.synapse_visible}"
        )
    print(
        "synapse_visible_sequence="
        + json.dumps([f"{r.method} {redact_text(r.path)}" for r in synapse_requests])
    )

    if not (200 <= http_status < 300):
        errors.append(f"{case_name}: apprise-api send failed with HTTP {http_status}: {redact_text(http_body)[:300]}")

    for req in requests:
        if not req.peer_tls:
            errors.append(f"{case_name}: request {req.method} {req.path} was not received over TLS")
        if "register" in req.path:
            errors.append(f"{case_name}: forbidden register request appeared: {req.method} {req.path}")
        if "/_matrix/client/versions" in req.path:
            errors.append(
                f"{case_name}: forbidden /_matrix/client/versions appeared after 404 discovery"
            )

    for disc_status, disc_bytes in discovery_responses:
        if disc_status != EXPECTED_DISCOVERY_STATUS or disc_bytes != EXPECTED_DISCOVERY_BYTES:
            errors.append(
                f"{case_name}: discovery response differed: expected "
                f"{EXPECTED_DISCOVERY_STATUS}/{EXPECTED_DISCOVERY_BYTES}B, got {disc_status}/{disc_bytes}B"
            )

    paths = [r.path for r in requests]
    if is_first:
        for marker in REQUIRED_FIRST_SEND_MARKERS:
            if not any(marker in p for p in paths):
                errors.append(f"{case_name}: missing required first-send marker {marker!r}")

    final_marker = "m.room.encrypted" if is_encrypted else "m.room.message"
    if not requests or final_marker not in requests[-1].path:
        last = requests[-1].path if requests else "<none>"
        errors.append(f"{case_name}: expected final request to contain {final_marker!r}, got {last!r}")

    if len(requests) != expected["full"]:
        errors.append(
            f"{case_name}: full request count {len(requests)} != recorded {expected['full']}"
        )
    if len(synapse_requests) != expected["synapse_visible"]:
        errors.append(
            f"{case_name}: synapse-visible count {len(synapse_requests)} != recorded {expected['synapse_visible']}"
        )

    return errors


def main() -> int:
    ports = parse_vm_ports(VM_YAML)
    cfg = parse_nix_apprise_config(NIX_FILE)
    ntfy_urls, (prod_matrix_url, _) = validate_production_config(cfg, ports)

    print(f"[nix] image={cfg.image}")
    print(f"[nix] environments={json.dumps(cfg.environments, sort_keys=True)}")
    print(f"[scheme] production_matrix_scheme={urllib.parse.urlsplit(prod_matrix_url).scheme}")

    # Sanity check: ensure a plain matrix:// URL is rejected by our validator.
    plain_matrix_url = prod_matrix_url.replace("matrixs://", "matrix://", 1)
    try:
        rewrite_matrix_url_for_local_tls(plain_matrix_url, 8448)
    except ValueError:
        print("[negative-check] plain matrix:// URL rejected as required")
    else:
        raise AssertionError("plain matrix:// URL was not rejected")

    with tempfile.TemporaryDirectory(prefix="apprise-matrix-measure-") as tmp:
        tmp_path = Path(tmp)
        cert_dir = tmp_path / "tls"
        cert_dir.mkdir()
        cert_path, key_path = generate_localhost_cert(cert_dir)

        with FakeMatrixServer(cert_path, key_path) as server:
            rewritten_matrix_url = rewrite_matrix_url_for_local_tls(prod_matrix_url, server.port)
            print(
                f"[scheme] local_matrix_scheme=matrixs host=127.0.0.1 port={server.port} "
                "path=/%23alerts query=rto=10&verify=no (dummy credentials)"
            )
            verify_apprise_destinations(ntfy_urls, prod_matrix_url, rewritten_matrix_url)

            all_errors: list[str] = []
            case_summaries: list[str] = []
            send_index = 0
            for mode in ("unencrypted", "encrypted"):
                is_encrypted = mode == "encrypted"
                server.state.room_mode = mode
                proc_dir = tmp_path / f"apprise-{mode}"
                with AppriseApiProcess(proc_dir, rewritten_matrix_url, cfg.environments) as api:
                    mode_failed = False
                    for step in ("first", "next"):
                        send_index += 1
                        case_name = f"{mode}_{step}"
                        server.state.reset_requests()
                        body = make_ascii_body(send_index)
                        status, resp_body = api.notify("Apprise timeout measurement", body)
                        reqs, disc = server.state.snapshot()
                        case_summaries.append(format_case_summary(case_name, status, reqs))
                        case_errors = evaluate_case(
                            case_name=case_name,
                            is_first=(step == "first"),
                            is_encrypted=is_encrypted,
                            http_status=status,
                            http_body=resp_body,
                            requests=reqs,
                            discovery_responses=disc,
                        )
                        if case_errors:
                            mode_failed = True
                        all_errors.extend(case_errors)
                    if mode_failed:
                        logs = api.read_logs()
                        if logs.strip():
                            print(f"\n--- redacted apprise-api logs ({mode}) ---")
                            print(logs[-1500:])

            print("\n=== FINAL REQUEST SEQUENCE SUMMARY ===")
            for summary in case_summaries:
                print(summary)

            if all_errors:
                print("\nMEASUREMENT FAILED:")
                for err in all_errors:
                    print(f"  - {err}")
                return 1

    print("\nMEASUREMENT PASSED: all four cases matched recorded counts and invariants.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
