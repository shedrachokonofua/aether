#!/usr/bin/env python3
"""Metatron Layer-2 Post-Quantum Cryptography Active Prober (TLS / SSH / JWKS).

Runs on `morpheus` (OCI outside-in vantage) and emits CycloneDX-1.7-aligned
JSONL observations for `metatron.crypto_posture`:
  - TLS: probes TLS 1.3 + X25519MLKEM768 (NIST L3) and MLKEM1024 (NIST L5 / CNSA 2.0)
         via OpenSSL 3.6+ `s_client`, recording negotiated group, protocol, and cert sigalg.
  - SSH: runs `ssh-audit -j` and checks for OpenSSH PQC KEX algorithms
         (`mlkem1024nistp384-sha384`, `mlkem768x25519-sha256`,
         `mlkem768nistp256-sha256`, `sntrup761x25519-sha512`).
  - JWKS: inspects OIDC discovery + `jwks_uri` for classical `RS256`/`ES256` vs `ML-DSA-*`.

Zero secrets, zero home credentials. All outputs are pure JSONL.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import urllib.error
import urllib.request
from typing import Any

PQ_TLS_LEVELS = {
    "MLKEM1024": 5,
    "SecP384r1MLKEM1024": 5,
    "X25519MLKEM768": 3,
    "SecP256r1MLKEM768": 3,
    "MLKEM768": 3,
    "MLKEM512": 1,
}

PQ_SSH_KEX_LEVELS = {
    "mlkem1024nistp384-sha384": 5,
    "mlkem768x25519-sha256": 3,
    "mlkem768nistp256-sha256": 3,
    "sntrup761x25519-sha512": 3,
    "sntrup761x25519-sha512@openssh.com": 3,
}

PQ_JWKS_ALG_LEVELS = {
    "ML-DSA-87": 5,
    "ML-DSA-65": 3,
    "ML-DSA-44": 2,
}


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def run_cmd(cmd: list[str], timeout: int = 15) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            cmd,
            input="",
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except FileNotFoundError as exc:
        return 127, "", str(exc)


def parse_s_client(stdout: str, stderr: str) -> dict[str, Any]:
    blob = f"{stdout}\n{stderr}"
    protocol = None
    cipher = None
    group = None
    peer_sig = None

    # OpenSSL 3.5+ `-brief` output uses "Protocol version:", "Ciphersuite:",
    # "Negotiated TLS1.3 group:" (PQ) or "Peer Temp Key:" (classical), and
    # "Signature type:". Retain non-brief fallbacks for cross-version safety.
    m = re.search(r"Protocol version:\s*(\S+)", blob)
    if not m:
        m = re.search(r"Protocol\s*:\s*(\S+)", blob)
    if m:
        protocol = m.group(1)

    m = re.search(r"Ciphersuite:\s*(\S+)", blob)
    if not m:
        m = re.search(r"Cipher\s*:\s*(\S+)", blob)
    if m:
        cipher = m.group(1)

    if not protocol or not cipher:
        m = re.search(r"New,\s*(TLSv[0-9.]+),\s*Cipher is\s*(\S+)", blob)
        if m:
            protocol = protocol or m.group(1)
            cipher = cipher or m.group(2)

    m = re.search(r"Negotiated TLS1\.3 group:\s*(\S+)", blob)
    if not m:
        m = re.search(r"Peer Temp Key:\s*([^,\n]+)", blob)
    if not m:
        m = re.search(r"Server Temp Key:\s*([^\n,]+)", blob)
    if m:
        group = m.group(1).strip()

    m = re.search(r"(?:Peer signature type|Signature type):\s*(\S+)", blob)
    if m:
        peer_sig = m.group(1).strip()

    return {
        "protocol": protocol,
        "cipher": cipher,
        "negotiated_group": group,
        "peer_signature_type": peer_sig,
    }


def probe_tls(target: str) -> dict[str, Any]:
    host, _, port_str = target.partition(":")
    port = int(port_str) if port_str else 443

    # Probe CNSA 2.0 Level-5 first (MLKEM1024), then hybrid Level-3 (X25519MLKEM768),
    # then default fallback to confirm classical-only downgrade.
    probe_groups = [
        ("MLKEM1024", "MLKEM1024:SecP384r1MLKEM1024"),
        ("X25519MLKEM768", "X25519MLKEM768:SecP256r1MLKEM768"),
        ("default", "X25519MLKEM768:MLKEM1024:X25519:P-256"),
    ]

    attempts: dict[str, Any] = {}
    best_group = None
    best_level = 0
    protocol = None
    peer_sig = None

    for label, groups in probe_groups:
        rc, out, err = run_cmd(
            [
                "openssl",
                "s_client",
                "-connect",
                f"{host}:{port}",
                "-servername",
                host,
                "-groups",
                groups,
                "-brief",
            ],
            timeout=15,
        )
        parsed = parse_s_client(out, err)
        parsed["exit_code"] = rc
        attempts[label] = parsed

        grp = parsed.get("negotiated_group")
        if grp and grp in PQ_TLS_LEVELS and PQ_TLS_LEVELS[grp] > best_level:
            best_level = PQ_TLS_LEVELS[grp]
            best_group = grp
        if parsed.get("protocol") and not protocol:
            protocol = parsed["protocol"]
        if parsed.get("peer_signature_type") and not peer_sig:
            peer_sig = parsed["peer_signature_type"]

    if not best_group:
        best_group = attempts.get("default", {}).get("negotiated_group")

    return {
        "observed_at": utc_now(),
        "vantage": "morpheus-oci",
        "probe_kind": "tls_kex",
        "crypto_role": "transport_kex",
        "target": f"{host}:{port}",
        "protocol": protocol,
        "negotiated_group": best_group,
        "peer_signature_type": peer_sig,
        "nist_quantum_security_level": best_level,
        "pq_ready": best_level >= 3,
        "cnsa2_ready": best_level >= 5,
        "attempts": attempts,
    }


def probe_ssh(target: str) -> dict[str, Any]:
    host, _, port_str = target.partition(":")
    port = int(port_str) if port_str else 22
    rc, out, err = run_cmd(["ssh-audit", "-j", "-p", str(port), host], timeout=20)
    kex_list: list[str] = []
    host_keys: list[str] = []
    parse_error = None

    if out.strip():
        try:
            data = json.loads(out)
            kex_list = [
                item["algorithm"] if isinstance(item, dict) else str(item)
                for item in data.get("kex", [])
            ]
            host_keys = [
                item["algorithm"] if isinstance(item, dict) else str(item)
                for item in data.get("key", [])
            ]
        except json.JSONDecodeError as exc:
            parse_error = str(exc)

    pq_kex = [alg for alg in kex_list if alg in PQ_SSH_KEX_LEVELS]
    best_level = max((PQ_SSH_KEX_LEVELS[a] for a in pq_kex), default=0)

    return {
        "observed_at": utc_now(),
        "vantage": "morpheus-oci",
        "probe_kind": "ssh_kex",
        "crypto_role": "transport_kex",
        "target": f"{host}:{port}",
        "exit_code": rc,
        "kex_algorithms": kex_list,
        "pq_kex_algorithms": pq_kex,
        "host_key_algorithms": host_keys,
        "nist_quantum_security_level": best_level,
        "pq_ready": best_level >= 3,
        "error": parse_error or (err.strip() if rc not in (0, 2, 3) else None),
    }


def fetch_json(url: str, headers: dict[str, str] | None = None, timeout: int = 15) -> dict[str, Any]:
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def probe_jwks(discovery_url: str, auth_header: str | None = None) -> dict[str, Any]:
    headers = {"User-Agent": "metatron-morpheus-pq-probe/1"}
    if auth_header:
        headers["X-Metatron-Auth"] = auth_header

    record: dict[str, Any] = {
        "observed_at": utc_now(),
        "vantage": "morpheus-oci",
        "probe_kind": "oidc_jwks",
        "crypto_role": "auth_signing",
        "target": discovery_url,
        "jwks_uri": None,
        "algorithms": [],
        "classical_algorithms": [],
        "pq_algorithms": [],
        "nist_quantum_security_level": 0,
        "pq_ready": False,
        "error": None,
    }
    try:
        doc = fetch_json(discovery_url, headers=headers)
        jwks_uri = doc.get("jwks_uri")
        record["jwks_uri"] = jwks_uri
        algs: set[str] = set()
        for alg in doc.get("id_token_signing_alg_values_supported", []) or []:
            if isinstance(alg, str):
                algs.add(alg)
        if jwks_uri:
            jwks = fetch_json(jwks_uri, headers=headers)
            for key in jwks.get("keys", []) or []:
                if isinstance(key, dict) and key.get("alg"):
                    algs.add(str(key["alg"]))

        sorted_algs = sorted(algs)
        pq_algs = [a for a in sorted_algs if a in PQ_JWKS_ALG_LEVELS]
        classical_algs = [a for a in sorted_algs if a not in PQ_JWKS_ALG_LEVELS]
        best_level = max((PQ_JWKS_ALG_LEVELS[a] for a in pq_algs), default=0)

        record["algorithms"] = sorted_algs
        record["pq_algorithms"] = pq_algs
        record["classical_algorithms"] = classical_algs
        record["nist_quantum_security_level"] = best_level
        record["pq_ready"] = bool(pq_algs) and not classical_algs
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, ValueError) as exc:
        record["error"] = str(exc)

    return record


def main() -> int:
    parser = argparse.ArgumentParser(description="Metatron PQ TLS/SSH/JWKS active prober")
    parser.add_argument("--tls", action="append", default=[], help="TLS target host[:port]")
    parser.add_argument("--ssh", action="append", default=[], help="SSH target host[:port]")
    parser.add_argument("--jwks", action="append", default=[], help="OIDC discovery URL")
    parser.add_argument("--auth-header", default="", help="Optional short-lived PQC X-Metatron-Auth header")
    parser.add_argument("--out", default="-", help="Output JSONL file path (default stdout)")
    args = parser.parse_args()

    results: list[dict[str, Any]] = []
    for target in args.tls:
        results.append(probe_tls(target))
    for target in args.ssh:
        results.append(probe_ssh(target))
    for url in args.jwks:
        results.append(probe_jwks(url, auth_header=args.auth_header or None))

    out_fh = sys.stdout if args.out == "-" else open(args.out, "w", encoding="utf-8")
    try:
        for row in results:
            out_fh.write(json.dumps(row, sort_keys=True) + "\n")
    finally:
        if out_fh is not sys.stdout:
            out_fh.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
