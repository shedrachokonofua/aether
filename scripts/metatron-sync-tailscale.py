#!/usr/bin/env python3
"""Sync Tailscale peers (including ML-KEM-768 hybrid-pq posture) into ClickHouse.

Writes append-only snapshots into `metatron.tailscale_devices_history` (supporting
Temporal Rewind `ASOF JOIN` queries over 90-day Zeek flows) and reloads
`metatron.tailscale_devices_dict`.

Auth: uses the read-only `cloud_audit` Tailscale OAuth client (scopes:
`devices:core:read`, `policy_file:read`, `auth_keys:read`) via OAuth2
client_credentials grant.

Optionally merges one or more local `tailscale status --json` snapshots
(`--status-json`) from `home-gateway-stack` (`tailscale0` + `tsadmin0`) to record
the live negotiated WireGuard protocol (`wg-v1-ts-pqh-v1` vs classical fallback).
"""

from __future__ import annotations

import argparse
import datetime as dt
import ipaddress
import json
import logging
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

LOG = logging.getLogger("metatron-sync-tailscale")
USER_AGENT = "aether-metatron-tailscale-sync/1.0 (+https://home.shdr.ch)"
TS_API_BASE = "https://api.tailscale.com/api/v2"

# Tailscale native ephemeral ML-KEM-768 hybrid post-quantum WireGuard landed in v1.106.3+
MIN_PQ_VERSION = (1, 106, 3)
SEMVER_RE = re.compile(r"(\d+)\.(\d+)\.(\d+)")


def parse_version_tuple(raw: str) -> tuple[int, int, int] | None:
    m = SEMVER_RE.search(raw or "")
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def is_hybrid_pq_capable(client_version: str) -> bool:
    ver = parse_version_tuple(client_version)
    return ver is not None and ver >= MIN_PQ_VERSION


def iso_to_ch_dt64(raw: str | None) -> str:
    if not raw:
        return "1970-01-01 00:00:00.000"
    s = raw.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(s).astimezone(dt.timezone.utc)
        return parsed.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    except ValueError:
        return "1970-01-01 00:00:00.000"


def now_ch_dt64() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]


def read_secret(path: str | None, env_var: str) -> str:
    if path and Path(path).is_file():
        return Path(path).read_text(encoding="utf-8").strip()
    return os.environ.get(env_var, "").strip()


def mint_oauth_token(client_id: str, client_secret: str, timeout: int = 30) -> str:
    body = urllib.parse.urlencode(
        {"client_id": client_id, "client_secret": client_secret, "grant_type": "client_credentials"}
    ).encode("utf-8")
    req = urllib.request.Request(
        f"{TS_API_BASE}/oauth/token",
        data=body,
        headers={
            "User-Agent": USER_AGENT,
            "Content-Type": "application/x-www-form-urlencoded",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    token = payload.get("access_token", "")
    if not token:
        raise RuntimeError("Tailscale OAuth token response missing access_token")
    return token


def fetch_tailscale_devices(access_token: str, tailnet: str = "-", timeout: int = 30) -> list[dict[str, Any]]:
    url = f"{TS_API_BASE}/tailnet/{urllib.parse.quote(tailnet, safe='')}/devices?fields=all"
    req = urllib.request.Request(
        url,
        headers={"User-Agent": USER_AGENT, "Authorization": f"Bearer {access_token}"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
    devices = payload.get("devices", [])
    if not isinstance(devices, list):
        raise RuntimeError("Unexpected Tailscale devices response shape")
    return devices


def load_live_peer_protocols(status_paths: list[str]) -> dict[str, str]:
    """Read local `tailscale status --json` exports to map peer IPv4 -> Protocol."""
    proto_by_ip: dict[str, str] = {}
    for p in status_paths:
        path = Path(p)
        if not path.is_file():
            LOG.warning("Status JSON file not found (skipping): %s", p)
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            LOG.warning("Failed parsing status JSON %s: %s", p, exc)
            continue
        peers = data.get("Peer") or {}
        if not isinstance(peers, dict):
            continue
        for peer in peers.values():
            if not isinstance(peer, dict):
                continue
            proto = str(peer.get("Protocol") or "").strip()
            if not proto:
                # Tailscale v1.106+ also exposes KeyExpiry / PeerAPIURL / hybrid-pq status;
                # if Peer is active with no Protocol field, record "classical".
                if peer.get("Active"):
                    proto = "classical"
                else:
                    continue
            for ip in peer.get("TailscaleIPs") or []:
                try:
                    addr = ipaddress.ip_address(ip)
                except ValueError:
                    continue
                if addr.version == 4:
                    # Prefer explicit wg-v1-ts-pqh-v1 if seen on either gateway interface
                    prev = proto_by_ip.get(str(addr))
                    if prev != "wg-v1-ts-pqh-v1":
                        proto_by_ip[str(addr)] = proto
    return proto_by_ip


def normalize_devices(
    devices: list[dict[str, Any]],
    proto_by_ip: dict[str, str],
    observed_at: str,
) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for dev in devices:
        addrs = dev.get("addresses") or []
        ipv4 = ""
        ipv6 = ""
        for a in addrs:
            try:
                parsed = ipaddress.ip_address(a)
            except ValueError:
                continue
            if parsed.version == 4 and not ipv4:
                ipv4 = str(parsed)
            elif parsed.version == 6 and not ipv6:
                ipv6 = str(parsed)
        if not ipv4:
            continue

        client_version = str(dev.get("clientVersion") or "")
        pq_capable = 1 if is_hybrid_pq_capable(client_version) else 0
        live_proto = proto_by_ip.get(ipv4)
        if live_proto:
            wg_proto = live_proto
            pq_active = 1 if ("pqh" in live_proto.lower() or "hybrid-pq" in live_proto.lower()) else 0
            evidence = "peer_status"
        else:
            wg_proto = "unknown"
            pq_active = 0
            evidence = "version_inferred"

        tags = dev.get("tags") or []
        if not isinstance(tags, list):
            tags = []

        rows.append(
            {
                "observed_at": observed_at,
                "device_id": str(dev.get("id") or ""),
                "node_id": str(dev.get("nodeId") or ""),
                "tailscale_ip": ipv4,
                "tailscale_ipv6": ipv6,
                "hostname": str(dev.get("hostname") or ""),
                "device_name": str(dev.get("name") or ""),
                "user_login": str(dev.get("user") or ""),
                "os": str(dev.get("os") or ""),
                "client_version": client_version,
                "tags": [str(t) for t in tags],
                "is_external": 1 if dev.get("isExternal") else 0,
                "authorized": 1 if dev.get("authorized", True) else 0,
                "online": 1 if dev.get("connectedToControl", True) else 0,
                "key_expiry_disabled": 1 if dev.get("keyExpiryDisabled") else 0,
                "hybrid_pq_capable": pq_capable,
                "hybrid_pq_active": pq_active,
                "wireguard_protocol": wg_proto,
                "pq_evidence_source": evidence,
                "last_seen": iso_to_ch_dt64(dev.get("lastSeen")),
            }
        )
    return rows


def ch_post(base_url: str, user: str, password: str, query: str, body: bytes | None = None, timeout: int = 30) -> str:
    url = f"{base_url.rstrip('/')}/?{urllib.parse.urlencode({'query': query})}"
    headers = {"User-Agent": USER_AGENT, "X-ClickHouse-User": user}
    if password:
        headers["X-ClickHouse-Key"] = password
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        err = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"ClickHouse HTTP {exc.code}: {err}") from exc


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Sync Tailscale devices & hybrid-pq status into ClickHouse.")
    p.add_argument("--tailnet", default=os.environ.get("TAILSCALE_TAILNET", "-"))
    p.add_argument("--oauth-client-id-file", default=os.environ.get("TAILSCALE_OAUTH_CLIENT_ID_FILE"))
    p.add_argument("--oauth-client-secret-file", default=os.environ.get("TAILSCALE_OAUTH_CLIENT_SECRET_FILE"))
    p.add_argument(
        "--status-json",
        action="append",
        default=[],
        help="Optional local `tailscale status --json` file path(s) for live wg-v1-ts-pqh-v1 verification",
    )
    p.add_argument("--clickhouse-url", default=os.environ.get("CLICKHOUSE_URL", "http://127.0.0.1:8123"))
    p.add_argument("--clickhouse-user", default=os.environ.get("CLICKHOUSE_USER", "aether"))
    p.add_argument("--clickhouse-password-file", default=os.environ.get("CLICKHOUSE_PASSWORD_FILE"))
    p.add_argument("--timeout", type=int, default=30)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--no-reload", action="store_true")
    p.add_argument("--verbose", action="store_true")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    client_id = read_secret(args.oauth_client_id_file, "TAILSCALE_OAUTH_CLIENT_ID")
    client_secret = read_secret(args.oauth_client_secret_file, "TAILSCALE_OAUTH_CLIENT_SECRET")
    if not client_id or not client_secret:
        LOG.error("Missing Tailscale OAuth credentials (set --oauth-client-id-file / --oauth-client-secret-file or env)")
        return 2

    ch_password = read_secret(args.clickhouse_password_file, "CLICKHOUSE_PASSWORD")

    token = mint_oauth_token(client_id, client_secret, timeout=args.timeout)
    devices = fetch_tailscale_devices(token, tailnet=args.tailnet, timeout=args.timeout)
    proto_by_ip = load_live_peer_protocols(args.status_json)
    observed_at = now_ch_dt64()
    rows = normalize_devices(devices, proto_by_ip, observed_at)

    non_pq = [
        {"hostname": r["hostname"], "ip": r["tailscale_ip"], "version": r["client_version"], "proto": r["wireguard_protocol"]}
        for r in rows
        if r["authorized"] and (not r["hybrid_pq_capable"] or (r["wireguard_protocol"] not in ("wg-v1-ts-pqh-v1", "unknown")))
    ]

    if args.dry_run:
        LOG.info("DRY-RUN: %d Tailscale devices normalized (%d non-PQ)", len(rows), len(non_pq))
    else:
        payload = "\n".join(json.dumps(r, separators=(",", ":")) for r in rows).encode("utf-8") + b"\n"
        ch_post(
            args.clickhouse_url,
            args.clickhouse_user,
            ch_password,
            "INSERT INTO metatron.tailscale_devices_history FORMAT JSONEachRow",
            body=payload,
            timeout=args.timeout,
        )
        if not args.no_reload:
            ch_post(
                args.clickhouse_url,
                args.clickhouse_user,
                ch_password,
                "SYSTEM RELOAD DICTIONARY metatron.tailscale_devices_dict",
                timeout=args.timeout,
            )
        LOG.info("Appended %d rows to metatron.tailscale_devices_history and reloaded tailscale_devices_dict", len(rows))

    print(
        json.dumps(
            {
                "observed_at": observed_at,
                "dry_run": args.dry_run,
                "devices_synced": len(rows),
                "hybrid_pq_capable_count": sum(r["hybrid_pq_capable"] for r in rows),
                "hybrid_pq_active_count": sum(r["hybrid_pq_active"] for r in rows),
                "classical_fallback_peers": non_pq,
            },
            indent=2,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
