#!/usr/bin/env python3
"""Metatron Post-Quantum L7 Auth Verifier for Caddy `forward_auth` on `link`.

Binds STRICTLY to loopback (`127.0.0.1:9455`). Verifies short-lived (`<= 10m`)
post-quantum tokens carried in `X-Metatron-Auth`:
  Format: v1.<alg>.<scan_id>.<exp_unix>.<sig_b64url>
  Allowed <alg>:
    - blake3-mac-256  (per-scan 256-bit keyed BLAKE3 MAC, 128-bit post-Grover)
    - ml-dsa-65       (FIPS 204 ML-DSA-65 via OpenSSL 3.5+ / oqsprovider)
    - ml-dsa-87       (FIPS 204 ML-DSA-87 via OpenSSL 3.5+ / oqsprovider)

Classical asymmetric/symmetric JWT algorithms (ES256, ES384, RS256, HS256,
EdDSA, etc.) are unconditionally rejected with HTTP 403.

Active scan grants are written ONLY over internal WireGuard (`10.1.0.10:9456`)
by `metatron-l4-lease` into `/run/metatron/active-scans/<scan_id>.json`.
"""

from __future__ import annotations

import argparse
import base64
import hmac
import ipaddress
import json
import os
import re
import struct
import subprocess
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

ALLOWED_ALGS = frozenset({"blake3-mac-256", "ml-dsa-65", "ml-dsa-87"})
SCAN_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
MAX_TOKEN_TTL_SECONDS = 600  # 10 minutes max per Metatron Design §3.5
CLOCK_SKEW_SECONDS = 15

# ---------------------------------------------------------------------------
# Spec-exact pure-Python BLAKE3 keyed-hash (256-bit output, zero external deps)
# Reference: https://github.com/BLAKE3-team/BLAKE3-specs/blob/master/blake3.pdf
# ---------------------------------------------------------------------------
_B3_IV = (
    0x6A09E667,
    0xBB67AE85,
    0x3C6EF372,
    0xA54FF53A,
    0x510E527F,
    0x9B05688C,
    0x1F83D9AB,
    0x5BE0CD19,
)
_B3_MSG_PERM = (2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8)
_B3_CHUNK_START = 1 << 0
_B3_CHUNK_END = 1 << 1
_B3_PARENT = 1 << 2
_B3_ROOT = 1 << 3
_B3_KEYED_HASH = 1 << 4
_MASK32 = 0xFFFFFFFF


def _rotr32(x: int, n: int) -> int:
    return ((x >> n) | ((x << (32 - n)) & _MASK32)) & _MASK32


def _b3_g(state: list[int], a: int, b: int, c: int, d: int, mx: int, my: int) -> None:
    state[a] = (state[a] + state[b] + mx) & _MASK32
    state[d] = _rotr32(state[d] ^ state[a], 16)
    state[c] = (state[c] + state[d]) & _MASK32
    state[b] = _rotr32(state[b] ^ state[c], 12)
    state[a] = (state[a] + state[b] + my) & _MASK32
    state[d] = _rotr32(state[d] ^ state[a], 8)
    state[c] = (state[c] + state[d]) & _MASK32
    state[b] = _rotr32(state[b] ^ state[c], 7)


def _b3_compress(
    cv: list[int], block: bytes, counter: int, block_len: int, flags: int
) -> list[int]:
    m = list(struct.unpack("<16I", block.ljust(64, b"\x00")))
    state = [
        cv[0], cv[1], cv[2], cv[3],
        cv[4], cv[5], cv[6], cv[7],
        _B3_IV[0], _B3_IV[1], _B3_IV[2], _B3_IV[3],
        counter & _MASK32,
        (counter >> 32) & _MASK32,
        block_len & _MASK32,
        flags & _MASK32,
    ]
    for round_idx in range(7):
        _b3_g(state, 0, 4, 8, 12, m[0], m[1])
        _b3_g(state, 1, 5, 9, 13, m[2], m[3])
        _b3_g(state, 2, 6, 10, 14, m[4], m[5])
        _b3_g(state, 3, 7, 11, 15, m[6], m[7])
        _b3_g(state, 0, 5, 10, 15, m[8], m[9])
        _b3_g(state, 1, 6, 11, 12, m[10], m[11])
        _b3_g(state, 2, 7, 8, 13, m[12], m[13])
        _b3_g(state, 3, 4, 9, 14, m[14], m[15])
        if round_idx < 6:
            m = [m[i] for i in _B3_MSG_PERM]
    for i in range(8):
        state[i] ^= state[i + 8]
        state[i + 8] ^= cv[i]
    return state


def blake3_keyed_mac(key: bytes, data: bytes) -> bytes:
    """Compute the 256-bit (32-byte) BLAKE3 keyed hash per official spec."""
    if len(key) != 32:
        raise ValueError("BLAKE3 keyed MAC requires a 32-byte (256-bit) key")
    key_words = list(struct.unpack("<8I", key))
    base_flags = _B3_KEYED_HASH

    def chunk_output(chunk: bytes, chunk_counter: int) -> tuple[list[int], bytes, int, int]:
        cv = list(key_words)
        if not chunk:
            return cv, b"", 0, base_flags | _B3_CHUNK_START | _B3_CHUNK_END
        blocks = [chunk[i : i + 64] for i in range(0, len(chunk), 64)]
        for idx, blk in enumerate(blocks[:-1]):
            f = base_flags | (_B3_CHUNK_START if idx == 0 else 0)
            cv = _b3_compress(cv, blk, chunk_counter, len(blk), f)[:8]
        last = blocks[-1]
        f = base_flags | (_B3_CHUNK_START if len(blocks) == 1 else 0) | _B3_CHUNK_END
        return cv, last, len(last), f

    def parent_cv(left: list[int], right: list[int]) -> list[int]:
        blk = struct.pack("<8I8I", *left, *right)
        return _b3_compress(key_words, blk, 0, 64, base_flags | _B3_PARENT)[:8]

    if len(data) <= 1024:
        cv, blk, blen, flags = chunk_output(data, 0)
        words = _b3_compress(cv, blk, 0, blen, flags | _B3_ROOT)[:8]
        return struct.pack("<8I", *words)

    cv_stack: list[list[int]] = []
    total_chunks = (len(data) + 1023) // 1024
    for c_idx in range(total_chunks):
        chunk = data[c_idx * 1024 : (c_idx + 1) * 1024]
        cv, blk, blen, flags = chunk_output(chunk, c_idx)
        is_last = c_idx == total_chunks - 1
        if is_last:
            new_cv = _b3_compress(cv, blk, c_idx, blen, flags)[:8]
            while len(cv_stack) > 1:
                new_cv = parent_cv(cv_stack.pop(), new_cv)
            left = cv_stack.pop()
            root_blk = struct.pack("<8I8I", *left, *new_cv)
            words = _b3_compress(
                key_words, root_blk, 0, 64, base_flags | _B3_PARENT | _B3_ROOT
            )[:8]
            return struct.pack("<8I", *words)
        new_cv = _b3_compress(cv, blk, c_idx, blen, flags)[:8]
        t = c_idx + 1
        while (t & 1) == 0:
            new_cv = parent_cv(cv_stack.pop(), new_cv)
            t >>= 1
        cv_stack.append(new_cv)

    raise AssertionError("unreachable")


def b64url_decode(segment: str) -> bytes:
    padding = "=" * (-len(segment) % 4)
    return base64.urlsafe_b64decode(segment + padding)


def verify_mldsa_openssl(pubkey_pem: str, message: bytes, signature: bytes) -> bool:
    """Verify FIPS 204 ML-DSA-65 / ML-DSA-87 signature via OpenSSL 3.5+."""
    with tempfile.TemporaryDirectory(prefix="metatron-mldsa-") as tmpdir:
        pub_path = os.path.join(tmpdir, "pub.pem")
        msg_path = os.path.join(tmpdir, "msg.bin")
        sig_path = os.path.join(tmpdir, "sig.bin")
        with open(pub_path, "w", encoding="utf-8") as fh:
            fh.write(pubkey_pem)
        with open(msg_path, "wb") as fh:
            fh.write(message)
        with open(sig_path, "wb") as fh:
            fh.write(signature)
        proc = subprocess.run(
            [
                "openssl",
                "pkeyutl",
                "-verify",
                "-rawin",
                "-pubin",
                "-inkey",
                pub_path,
                "-in",
                msg_path,
                "-sigfile",
                sig_path,
            ],
            capture_output=True,
            timeout=5,
            check=False,
        )
        return proc.returncode == 0


def verify_token(
    header_value: str,
    grants_dir: Path,
    client_ip: str,
    target_host: str,
    now_epoch: int | None = None,
) -> tuple[bool, dict[str, Any]]:
    now = int(time.time()) if now_epoch is None else now_epoch
    parts = header_value.strip().split(".")
    if len(parts) != 5 or parts[0] != "v1":
        return False, {"error": "malformed_token"}

    _, alg, scan_id, exp_str, sig_b64 = parts
    alg_lower = alg.lower()
    if alg_lower not in ALLOWED_ALGS:
        return False, {"error": "classical_algorithm_forbidden", "alg": alg}

    if not SCAN_ID_RE.match(scan_id):
        return False, {"error": "invalid_scan_id"}

    try:
        exp = int(exp_str)
    except ValueError:
        return False, {"error": "invalid_exp"}

    if exp < now - CLOCK_SKEW_SECONDS:
        return False, {"error": "token_expired"}
    if exp > now + MAX_TOKEN_TTL_SECONDS + CLOCK_SKEW_SECONDS:
        return False, {"error": "token_ttl_exceeds_limit"}

    grant_path = grants_dir / f"{scan_id}.json"
    if not grant_path.is_file():
        return False, {"error": "unknown_scan_id"}

    try:
        grant = json.loads(grant_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False, {"error": "grant_unreadable"}

    grant_exp = int(grant.get("expires_at", 0))
    if now > grant_exp + CLOCK_SKEW_SECONDS:
        return False, {"error": "grant_expired"}
    if exp > grant_exp + CLOCK_SKEW_SECONDS:
        return False, {"error": "token_exceeds_grant_expiry"}

    if str(grant.get("alg", "")).lower() != alg_lower:
        return False, {"error": "alg_mismatch"}

    allowed_ip = grant.get("source_ip")
    if allowed_ip and client_ip:
        try:
            if ipaddress.ip_address(allowed_ip) != ipaddress.ip_address(client_ip):
                return False, {"error": "source_ip_mismatch"}
        except ValueError:
            return False, {"error": "invalid_ip"}

    allowed_hosts = grant.get("allowed_hosts") or []
    host_norm = target_host.split(":")[0].lower().strip()
    if allowed_hosts and host_norm not in [h.lower().strip() for h in allowed_hosts]:
        return False, {"error": "target_host_not_allowed"}

    try:
        sig_bytes = b64url_decode(sig_b64)
    except Exception:
        return False, {"error": "invalid_signature_encoding"}

    canonical_msg = f"v1|{alg_lower}|{scan_id}|{exp}|{host_norm}".encode("utf-8")

    if alg_lower == "blake3-mac-256":
        key_hex = grant.get("key_hex", "")
        try:
            key_bytes = bytes.fromhex(key_hex)
            expected = blake3_keyed_mac(key_bytes, canonical_msg)
        except ValueError:
            return False, {"error": "invalid_grant_key"}
        if not hmac.compare_digest(expected, sig_bytes):
            return False, {"error": "mac_verification_failed"}
    else:
        pubkey_pem = grant.get("pubkey_pem", "")
        if "PUBLIC KEY" not in pubkey_pem:
            return False, {"error": "missing_mldsa_pubkey"}
        if not verify_mldsa_openssl(pubkey_pem, canonical_msg, sig_bytes):
            return False, {"error": "mldsa_verification_failed"}

    return True, {
        "verified": True,
        "scan_id": scan_id,
        "alg": alg_lower,
        "expires_at": exp,
    }


def make_handler(grants_dir: Path) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            # Never log raw token headers; emit minimal structured line to journald.
            pass

        def _send_json(self, code: int, payload: dict[str, Any], extra_headers: dict[str, str] | None = None) -> None:
            body = json.dumps(payload, sort_keys=True).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/healthz":
                self._send_json(200, {"status": "ok", "allowed_algs": sorted(ALLOWED_ALGS)})
                return
            if self.path.split("?")[0] != "/verify":
                self._send_json(404, {"error": "not_found"})
                return

            auth_hdr = self.headers.get("X-Metatron-Auth", "")
            client_ip = self.headers.get("X-Metatron-Client-IP", "")
            target_host = self.headers.get("X-Metatron-Host", "")

            ok, info = verify_token(auth_hdr, grants_dir, client_ip, target_host)
            if ok:
                self._send_json(
                    200,
                    info,
                    extra_headers={
                        "X-Metatron-Verified": "true",
                        "X-Metatron-Scan-Id": str(info["scan_id"]),
                        "X-Metatron-Auth-Mode": str(info["alg"]),
                    },
                )
            else:
                self._send_json(403, info)

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description="Metatron PQC L7 auth verifier for Caddy forward_auth")
    parser.add_argument("--bind", default="127.0.0.1", help="Loopback bind IP (must be 127.0.0.1 or ::1)")
    parser.add_argument("--port", type=int, default=9455, help="Bind port (default 9455)")
    parser.add_argument("--grants-dir", default="/run/metatron/active-scans", help="Directory holding active scan grants")
    args = parser.parse_args()

    addr = ipaddress.ip_address(args.bind)
    if not addr.is_loopback:
        raise SystemExit(f"REFUSED: metatron-pqc-auth must bind loopback only, got {args.bind}")

    grants_dir = Path(args.grants_dir)
    grants_dir.mkdir(parents=True, exist_ok=True)

    server = ThreadingHTTPServer((args.bind, args.port), make_handler(grants_dir))
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
