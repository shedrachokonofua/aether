#!/usr/bin/env python3
"""Metatron Internal WireGuard L4 Lease & Ephemeral L7 Grant Daemon on `link`.

Binds STRICTLY to `10.1.0.10:9456` (internal WireGuard ONLY — unreachable from
the public internet and unreachable from `morpheus`, which has no WireGuard).

Responsibilities:
  1. `POST /v1/lease-l4`:
     Adds a scanned public IP to the kernel-expiring `nftables` timeout set
     (`table inet metatron_l4_lease`, `active_v4` / `active_v6`, max TTL 900s / 15m).
     Because the timeout lives in the Linux kernel, port-sweep exemptions
     self-expire automatically even if home crashes or this daemon stops.
  2. `DELETE /v1/lease-l4`:
     Early revocation of an L4 lease once a sweep finishes.
  3. `POST /v1/l7-scan-grant`:
     Provisions a short-lived (`<= 600s`) per-scan `blake3-mac-256` key or
     `ml-dsa-65`/`ml-dsa-87` public key into `/run/metatron/active-scans/<scan_id>.json`
     consumed locally by `metatron-pqc-auth` (`127.0.0.1:9455`).

Every control-plane call MUST authenticate via a 256-bit `BLAKE3-MAC` header:
  `X-Metatron-Control-Auth: v1.blake3-mac-256.<ts_unix>.<mac_b64url>`
using the shared 32-byte key in `/etc/metatron/lease-control.key`.
"""

from __future__ import annotations

import argparse
import base64
import grp
import hmac
import importlib.util
import ipaddress
import json
import os
import re
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

MAX_L4_TTL_SECONDS = 900  # 15 minutes hard ceiling
MAX_L7_TTL_SECONDS = 600  # 10 minutes hard ceiling
CONTROL_WINDOW_SECONDS = 60
ALLOWED_L7_ALGS = frozenset({"blake3-mac-256", "ml-dsa-65", "ml-dsa-87"})
SCAN_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")

# Reuse the spec-exact BLAKE3 keyed MAC helper from sibling metatron-pqc-auth.py.
_AUTH_MOD_PATH = Path(__file__).resolve().parent / "metatron-pqc-auth.py"
_SPEC = importlib.util.spec_from_file_location("metatron_pqc_auth", _AUTH_MOD_PATH)
assert _SPEC and _SPEC.loader
_AUTH_MOD = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_AUTH_MOD)
blake3_keyed_mac = _AUTH_MOD.blake3_keyed_mac
b64url_decode = _AUTH_MOD.b64url_decode


def validate_public_ip(raw_ip: str) -> ipaddress.IPv4Address | ipaddress.IPv6Address:
    ip = ipaddress.ip_address(raw_ip.strip())
    if (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    ):
        raise ValueError(f"non-public IP refused: {raw_ip}")
    # Also reject CGNAT / Tailscale 100.64.0.0/10 explicitly.
    if isinstance(ip, ipaddress.IPv4Address) and ip in ipaddress.ip_network("100.64.0.0/10"):
        raise ValueError(f"CGNAT/Tailscale IP refused: {raw_ip}")
    return ip


def nft_add_lease(ip: ipaddress.IPv4Address | ipaddress.IPv6Address, ttl: int) -> None:
    set_name = "active_v4" if ip.version == 4 else "active_v6"
    # Delete first (ignore missing) then add with fresh kernel timeout so re-grants clamp cleanly.
    subprocess.run(
        ["/usr/sbin/nft", "delete", "element", "inet", "metatron_l4_lease", set_name, f"{{ {ip} }}"],
        capture_output=True,
        check=False,
    )
    proc = subprocess.run(
        [
            "/usr/sbin/nft",
            "add",
            "element",
            "inet",
            "metatron_l4_lease",
            set_name,
            f"{{ {ip} timeout {ttl}s }}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"nft add element failed: {proc.stderr.strip()}")

    # Clear any stale CrowdSec LAPI ban for this IP without creating a permanent allowlist.
    if Path("/usr/bin/cscli").exists() or Path("/usr/local/bin/cscli").exists():
        subprocess.run(
            ["cscli", "decisions", "delete", "--ip", str(ip)],
            capture_output=True,
            check=False,
        )


def nft_delete_lease(ip: ipaddress.IPv4Address | ipaddress.IPv6Address) -> None:
    set_name = "active_v4" if ip.version == 4 else "active_v6"
    subprocess.run(
        ["/usr/sbin/nft", "delete", "element", "inet", "metatron_l4_lease", set_name, f"{{ {ip} }}"],
        capture_output=True,
        check=False,
    )


def purge_expired_grants(grants_dir: Path) -> None:
    now = int(time.time())
    for p in grants_dir.glob("*.json"):
        try:
            data = json.loads(p.read_text(encoding="utf-8"))
            if now > int(data.get("expires_at", 0)) + 60:
                p.unlink(missing_ok=True)
        except Exception:
            p.unlink(missing_ok=True)


def verify_control_mac(control_key: bytes, header_value: str, method: str, path: str, body: bytes) -> bool:
    parts = header_value.strip().split(".")
    if len(parts) != 4 or parts[0] != "v1" or parts[1] != "blake3-mac-256":
        return False
    try:
        ts = int(parts[2])
        provided = b64url_decode(parts[3])
    except Exception:
        return False
    now = int(time.time())
    if abs(now - ts) > CONTROL_WINDOW_SECONDS:
        return False
    canonical = f"control|v1|{ts}|{method}|{path}|".encode("utf-8") + body
    expected = blake3_keyed_mac(control_key, canonical)
    return hmac.compare_digest(expected, provided)


def make_handler(control_key: bytes, grants_dir: Path, auth_group: str, dry_run: bool) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            pass

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            data = json.dumps(payload, sort_keys=True).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _read_body(self) -> bytes:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > 65536:
                raise ValueError("body_too_large")
            return self.rfile.read(length) if length else b""

        def _require_auth(self, method: str, body: bytes) -> bool:
            hdr = self.headers.get("X-Metatron-Control-Auth", "")
            if not verify_control_mac(control_key, hdr, method, self.path, body):
                self._send_json(403, {"error": "control_auth_failed"})
                return False
            return True

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/healthz":
                purge_expired_grants(grants_dir)
                self._send_json(
                    200,
                    {
                        "status": "ok",
                        "max_l4_ttl_seconds": MAX_L4_TTL_SECONDS,
                        "max_l7_ttl_seconds": MAX_L7_TTL_SECONDS,
                        "active_l7_grants": len(list(grants_dir.glob("*.json"))),
                    },
                )
                return
            self._send_json(404, {"error": "not_found"})

        def do_POST(self) -> None:  # noqa: N802
            try:
                body = self._read_body()
            except ValueError as exc:
                self._send_json(400, {"error": str(exc)})
                return
            if not self._require_auth("POST", body):
                return

            try:
                req = json.loads(body.decode("utf-8"))
            except json.JSONDecodeError:
                self._send_json(400, {"error": "invalid_json"})
                return

            if self.path == "/v1/lease-l4":
                try:
                    ip = validate_public_ip(str(req["ip"]))
                    ttl = int(req.get("ttl_seconds", MAX_L4_TTL_SECONDS))
                except (KeyError, ValueError, TypeError) as exc:
                    self._send_json(400, {"error": str(exc)})
                    return
                if ttl < 1 or ttl > MAX_L4_TTL_SECONDS:
                    self._send_json(400, {"error": f"ttl_seconds must be 1..{MAX_L4_TTL_SECONDS}"})
                    return
                if not dry_run:
                    try:
                        nft_add_lease(ip, ttl)
                    except RuntimeError as exc:
                        self._send_json(500, {"error": str(exc)})
                        return
                self._send_json(
                    200,
                    {
                        "status": "leased",
                        "ip": str(ip),
                        "ttl_seconds": ttl,
                        "expires_at": int(time.time()) + ttl,
                        "kernel_enforced": True,
                    },
                )
                return

            if self.path == "/v1/l7-scan-grant":
                purge_expired_grants(grants_dir)
                scan_id = str(req.get("scan_id", ""))
                alg = str(req.get("alg", "")).lower()
                ttl = int(req.get("ttl_seconds", MAX_L7_TTL_SECONDS))
                if not SCAN_ID_RE.match(scan_id):
                    self._send_json(400, {"error": "invalid_scan_id"})
                    return
                if alg not in ALLOWED_L7_ALGS:
                    self._send_json(400, {"error": "classical_algorithm_forbidden"})
                    return
                if ttl < 1 or ttl > MAX_L7_TTL_SECONDS:
                    self._send_json(400, {"error": f"ttl_seconds must be 1..{MAX_L7_TTL_SECONDS}"})
                    return

                grant: dict[str, Any] = {
                    "scan_id": scan_id,
                    "alg": alg,
                    "expires_at": int(time.time()) + ttl,
                    "allowed_hosts": req.get("allowed_hosts") or [],
                }
                if req.get("source_ip"):
                    try:
                        grant["source_ip"] = str(validate_public_ip(str(req["source_ip"])))
                    except ValueError as exc:
                        self._send_json(400, {"error": str(exc)})
                        return

                if alg == "blake3-mac-256":
                    key_hex = str(req.get("key_hex", ""))
                    try:
                        if len(bytes.fromhex(key_hex)) != 32:
                            raise ValueError("key must be 32 bytes (64 hex chars)")
                    except ValueError as exc:
                        self._send_json(400, {"error": str(exc)})
                        return
                    grant["key_hex"] = key_hex
                else:
                    pubkey_pem = str(req.get("pubkey_pem", ""))
                    if "PUBLIC KEY" not in pubkey_pem:
                        self._send_json(400, {"error": "pubkey_pem required for ML-DSA"})
                        return
                    grant["pubkey_pem"] = pubkey_pem

                tmp_path = grants_dir / f".{scan_id}.tmp"
                final_path = grants_dir / f"{scan_id}.json"
                tmp_path.write_text(json.dumps(grant, sort_keys=True), encoding="utf-8")
                os.chmod(tmp_path, 0o640)
                try:
                    gid = grp.getgrnam(auth_group).gr_gid
                    os.chown(tmp_path, 0, gid)
                except (KeyError, PermissionError):
                    pass
                tmp_path.replace(final_path)
                self._send_json(200, {"status": "granted", "scan_id": scan_id, "alg": alg, "expires_at": grant["expires_at"]})
                return

            self._send_json(404, {"error": "not_found"})

        def do_DELETE(self) -> None:  # noqa: N802
            try:
                body = self._read_body()
            except ValueError as exc:
                self._send_json(400, {"error": str(exc)})
                return
            if not self._require_auth("DELETE", body):
                return
            if self.path != "/v1/lease-l4":
                self._send_json(404, {"error": "not_found"})
                return
            try:
                req = json.loads(body.decode("utf-8"))
                ip = validate_public_ip(str(req["ip"]))
            except (json.JSONDecodeError, KeyError, ValueError) as exc:
                self._send_json(400, {"error": str(exc)})
                return
            if not dry_run:
                nft_delete_lease(ip)
            self._send_json(200, {"status": "revoked", "ip": str(ip)})

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description="Metatron internal WG L4 nftables lease daemon")
    parser.add_argument("--bind", default="10.1.0.10", help="Internal WG bind IP (must be 10.1.0.10)")
    parser.add_argument("--port", type=int, default=9456, help="Bind port (default 9456)")
    parser.add_argument("--key-file", default="/etc/metatron/lease-control.key", help="32-byte hex control key file")
    parser.add_argument("--grants-dir", default="/run/metatron/active-scans", help="Active L7 scan grants dir")
    parser.add_argument("--auth-group", default="metatron-auth", help="Group granted read access to L7 grants")
    parser.add_argument("--allow-loopback-test", action="store_true", help="Permit 127.0.0.1 bind in offline self-tests only")
    parser.add_argument("--dry-run", action="store_true", help="Do not mutate nftables (self-tests only)")
    args = parser.parse_args()

    allowed_binds = {"10.1.0.10"}
    if args.allow_loopback_test:
        allowed_binds.add("127.0.0.1")
    if args.bind not in allowed_binds:
        raise SystemExit(f"REFUSED: metatron-l4-lease must bind internal WG 10.1.0.10 ONLY, got {args.bind}")

    key_hex = Path(args.key_file).read_text(encoding="utf-8").strip()
    control_key = bytes.fromhex(key_hex)
    if len(control_key) != 32:
        raise SystemExit("REFUSED: lease-control.key must contain exactly 32 bytes (64 hex chars)")

    grants_dir = Path(args.grants_dir)
    grants_dir.mkdir(parents=True, exist_ok=True)

    server = ThreadingHTTPServer(
        (args.bind, args.port),
        make_handler(control_key, grants_dir, args.auth_group, args.dry_run),
    )
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
