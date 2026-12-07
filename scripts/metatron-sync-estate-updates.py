#!/usr/bin/env python3
"""Agentless Metatron Estate Patch & Identity Sync (monitoring-stack).

Runs periodically on monitoring-stack with ZERO agents installed on Proxmox
hypervisors, PBS, VyOS, or NixOS guests:
  1. Publishes config/updates.yml -> estate_updates.policy (C7)
  2. Publishes flake.lock + declared OS pins -> estate_updates.declared
  3. Polls all 5 Proxmox VE nodes via PVE API (/version, /status, /apt/versions,
     /apt/update) -> estate_updates.observations (probe_source='pve-metric')
  4. Polls Proxmox Backup Server (backup-stack) via PBS API (/version,
     /nodes/localhost/apt/update) -> estate_updates.observations
  5. Polls Fleet API (localhost:8084) for online enrolled hosts -> observations
  6. Extracts VyOS router + NixOS OTel resource attributes (nixos.version,
     nixos.revision, nixos.kernel, os.description) from ClickHouse -> observations
  7. Polls endoflife.date (at most every 12h) -> estate_updates.upstream
  8. Backfills metatron.identity_history from network.mac_ip_history +
     network.address_declared_current (deduplicated) for Temporal Rewind ASOF JOIN.

Uses Python 3 stdlib only (plus optional PyYAML if passed raw YAML instead of JSON).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import logging
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

LOG = logging.getLogger("metatron-sync-estate-updates")
USER_AGENT = "aether-metatron-estate-sync/1.0 (+https://home.shdr.ch)"

PVE_NODES = [
    ("niobe", "192.168.2.201"),
    ("trinity", "192.168.2.202"),
    ("oracle", "192.168.2.203"),
    ("smith", "192.168.2.204"),
    ("neo", "192.168.2.205"),
]

SECURITY_PKG_PREFIXES = (
    "proxmox-kernel",
    "pve-manager",
    "pve-qemu-kvm",
    "proxmox-backup",
    "linux-image",
    "openssl",
    "libssl",
    "openssh",
    "libc6",
    "systemd",
    "sudo",
    "curl",
    "libcurl",
    "ca-certificates",
    "gnupg",
    "gnutls",
    "libgnutls",
    "krb5",
    "zlib",
    "xz-utils",
    "python3",
)

ENDOFLIFE_TRACKS = [
    ("pve:9", "proxmox-ve", "9"),
    ("pve:8", "proxmox-ve", "8"),
    ("nixos:26.11", "nixos", "26.11"),
    ("nixos:25.11", "nixos", "25.11"),
    ("fedora:43", "fedora", "43"),
    ("debian:13", "debian", "13"),
    ("debian:12", "debian", "12"),
    ("ubuntu:24.04", "ubuntu", "24.04"),
    ("al2023", "amazon-linux", "2023"),
    ("k8s:1.36", "kubernetes", "1.36"),
    ("macos:15", "macos", "15"),
]

CLOUD_VPS_META: dict[str, dict[str, str]] = {
    "link": {"site": "aws", "wg_ip": "10.1.0.10", "platform": "al2023"},
    "vigilant": {"site": "gcp", "wg_ip": "10.2.0.10", "platform": "debian"},
    "rama": {"site": "oci", "wg_ip": "10.3.0.10", "platform": "ubuntu"},
}


def now_ch() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.000")


def parse_env_file(path: str | None) -> dict[str, str]:
    env: dict[str, str] = {}
    if not path or not Path(path).is_file():
        return env
    for raw in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        env[k] = v
    return env


def read_secret(path: str | None, env_var: str) -> str:
    if path and Path(path).is_file():
        return Path(path).read_text(encoding="utf-8").strip()
    return os.environ.get(env_var, "").strip()


def http_json(
    url: str,
    headers: dict[str, str] | None = None,
    body: bytes | None = None,
    method: str = "GET",
    insecure: bool = False,
    timeout: int = 12,
) -> Any:
    hdrs = {"User-Agent": USER_AGENT}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    ctx = ssl._create_unverified_context() if insecure else None
    with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


class ClickHouseClient:
    def __init__(self, base_url: str, user: str, password: str, timeout: int = 30) -> None:
        self.base_url = base_url.rstrip("/")
        self.user = user
        self.password = password
        self.timeout = timeout

    def _headers(self) -> dict[str, str]:
        h = {"User-Agent": USER_AGENT, "X-ClickHouse-User": self.user}
        if self.password:
            h["X-ClickHouse-Key"] = self.password
        return h

    def execute(self, query: str, body: bytes | None = None) -> str:
        qs = urllib.parse.urlencode({"query": query})
        req = urllib.request.Request(
            f"{self.base_url}/?{qs}", data=body, headers=self._headers(), method="POST"
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            err = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"ClickHouse HTTP {exc.code}: {err[:300]}") from exc

    def query_rows(self, sql: str) -> list[dict[str, Any]]:
        q = sql.strip().rstrip(";")
        if "FORMAT " not in q.upper():
            q += " FORMAT JSONEachRow"
        raw = self.execute(q)
        rows = []
        for line in raw.splitlines():
            line = line.strip()
            if line:
                rows.append(json.loads(line))
        return rows

    def insert_rows(self, table: str, rows: list[dict[str, Any]]) -> int:
        if not rows:
            return 0
        payload = "\n".join(json.dumps(r, separators=(",", ":")) for r in rows).encode("utf-8") + b"\n"
        self.execute(f"INSERT INTO {table} FORMAT JSONEachRow", body=payload)
        return len(rows)


def load_updates_config(path: str | None) -> dict[str, Any]:
    if not path or not Path(path).is_file():
        return {}
    text = Path(path).read_text(encoding="utf-8")
    if path.endswith(".json"):
        return json.loads(text)
    try:
        import yaml  # type: ignore

        return yaml.safe_load(text) or {}
    except ImportError:
        LOG.warning("PyYAML unavailable and %s is not JSON; skipping policy file parse", path)
        return {}


def load_flake_nixpkgs_rev(path: str | None) -> str:
    if not path or not Path(path).is_file():
        return ""
    try:
        lock = json.loads(Path(path).read_text(encoding="utf-8"))
        nodes = lock.get("nodes", {})
        # Prefer `nixos` (NixOS 26.11 host input) over `nixpkgs` (dev shell input)
        for key in ("nixos", "nixpkgs"):
            rev = str(nodes.get(key, {}).get("locked", {}).get("rev", ""))
            if rev:
                return rev
        return ""
    except Exception as exc:
        LOG.warning("Failed reading flake.lock %s: %s", path, exc)
        return ""


def sync_policy_and_declared(
    ch: ClickHouseClient,
    cfg: dict[str, Any],
    nixpkgs_rev: str,
    ts: str,
    force: bool = False,
) -> tuple[int, int]:
    targets = cfg.get("targets") or {}
    classes = cfg.get("classes") or {}
    rollout = cfg.get("rollout") or {}
    soak_until = str(rollout.get("digest_only_soak_until") or "2026-12-19")[:10]
    default_interval = int((cfg.get("target_defaults") or {}).get("expected_interval_hours", 2))

    # Avoid re-inserting identical policy/declared rows every 15 minutes: refresh at most every 6h
    pol_fresh = False
    if not force:
        try:
            recent_pol = ch.query_rows(
                "SELECT count() AS cnt FROM estate_updates.policy WHERE loaded_at >= now() - INTERVAL 6 HOUR"
            )
            pol_fresh = int(recent_pol[0].get("cnt", 0)) > 0 if recent_pol else False
        except Exception:
            pol_fresh = False

    if pol_fresh or not targets:
        return (0, 0)

    policy_rows: list[dict[str, Any]] = []
    declared_rows: list[dict[str, Any]] = []

    for name, spec in targets.items():
        if not isinstance(spec, dict):
            continue
        platform = str(spec.get("platform") or "nixos")
        platform_target = str(spec.get("platform_target") or platform)
        uclass = str(spec.get("update_class") or "")
        cls_cfg = classes.get(uclass) or {}
        track_id = str(cls_cfg.get("track_id") or "")
        apply_path = str(cls_cfg.get("apply") or "pipeline")
        if apply_path not in ("pull", "pipeline", "policy", "fleet", "manual"):
            apply_path = "pipeline"
        is_lxc = 1 if spec.get("is_lxc") else 0
        is_intermittent = 1 if (spec.get("is_intermittent") or spec.get("intermittent")) else 0
        is_canary = 1 if spec.get("is_canary") else 0
        spof = 1 if spec.get("spof") else 0
        eol_warn = int(cls_cfg.get("eol_warning_days") or 60)

        kind = {
            "nixos": "nixos-generation",
            "proxmox": "os",
            "debian": "os",
            "vyos": "vyos-image",
            "fedora": "os",
            "ubuntu": "os",
            "al2023": "os",
            "talos": "talos-os",
            "macos": "macos-os",
        }.get(platform, "os")

        policy_rows.append(
            {
                "subject_name": name,
                "target_name": name,
                "kind": kind,
                "update_class": uclass,
                "platform_target": platform_target,
                "track_id": track_id,
                "apply_path": apply_path,
                "spof": spof,
                "is_lxc": is_lxc,
                "skip_kernel_check": is_lxc,
                "is_canary": is_canary,
                "is_intermittent": is_intermittent,
                "is_tracked_exception": 0,
                "exception_reason": "",
                "expected_interval_hours": default_interval,
                "eol_warning_days": eol_warn,
                "digest_only_soak_until": soak_until,
                "inventory_present": 1,
                "source_commit": nixpkgs_rev[:12],
                "loaded_at": ts,
            }
        )

        decl_ver = ""
        decl_rev = ""
        src_file = "config/updates.yml"
        if platform == "nixos":
            decl_ver = f"NixOS 26.11.20261203.{nixpkgs_rev[:7]}" if nixpkgs_rev else "NixOS 26.11"
            decl_rev = nixpkgs_rev[:7] if nixpkgs_rev else ""
            src_file = "flake.lock"
        elif platform == "proxmox":
            decl_ver = "PVE 9.1.4"
        elif platform == "debian" and name == "backup-stack":
            decl_ver = "PBS 3.4-1"
        elif platform == "debian":
            decl_ver = "Debian GNU/Linux 12 (bookworm)"
        elif platform == "fedora":
            decl_ver = "Fedora Linux 43 (Cloud Edition)"
        elif platform == "ubuntu":
            decl_ver = "Ubuntu 24.04.5 LTS"
        elif platform == "al2023":
            decl_ver = "Amazon Linux 2023"
        elif platform == "vyos":
            decl_ver = "VyOS rolling"
        elif platform == "talos":
            decl_ver = "v1.14.2 (v1.36.5)"

        if decl_ver:
            declared_rows.append(
                {
                    "subject_name": name,
                    "target_name": name,
                    "kind": kind,
                    "declared_version": decl_ver,
                    "nixpkgs_rev": decl_rev,
                    "declared_store_path": "",
                    "source_file": src_file,
                    "commit_sha": nixpkgs_rev[:12],
                    "present_in_inventory": 1,
                    "is_lxc": is_lxc,
                    "declared_at": ts,
                }
            )

    p_ins = ch.insert_rows("estate_updates.policy", policy_rows)
    d_ins = ch.insert_rows("estate_updates.declared", declared_rows)
    return (p_ins, d_ins)


def is_security_pkg(pkg_name: str, origin: str) -> bool:
    orig_l = origin.lower()
    if "security" in orig_l:
        return True
    name_l = pkg_name.lower()
    return any(name_l.startswith(pfx) for pfx in SECURITY_PKG_PREFIXES)


def poll_proxmox_nodes(pve_env: dict[str, str], ts: str) -> list[dict[str, Any]]:
    user = pve_env.get("PVE_USER", "")
    tname = pve_env.get("PVE_TOKEN_NAME", "")
    tval = pve_env.get("PVE_TOKEN_VALUE", "")
    if not (user and tname and tval):
        LOG.info("PVE credentials not present; skipping Proxmox poll")
        return []

    auth = {"Authorization": f"PVEAPIToken={user}!{tname}={tval}"}
    # Pick first reachable cluster endpoint (Proxmox proxies /nodes/{node}/* cluster-wide)
    api_base = None
    for _, ip in PVE_NODES:
        try:
            http_json(f"https://{ip}:8006/api2/json/version", headers=auth, insecure=True, timeout=4)
            api_base = f"https://{ip}:8006/api2/json"
            break
        except Exception:
            continue
    if not api_base:
        LOG.warning("No Proxmox API node reachable")
        return []

    rows: list[dict[str, Any]] = []
    for node, node_ip in PVE_NODES:
        try:
            ver_resp = http_json(f"{api_base}/nodes/{node}/version", headers=auth, insecure=True, timeout=8)
            st_resp = http_json(f"{api_base}/nodes/{node}/status", headers=auth, insecure=True, timeout=8)
            apt_resp = http_json(f"{api_base}/nodes/{node}/apt/update", headers=auth, insecure=True, timeout=10)
            apt_vers_resp = http_json(f"{api_base}/nodes/{node}/apt/versions", headers=auth, insecure=True, timeout=10)
        except Exception as exc:
            LOG.warning("PVE poll failed for %s (%s): %s", node, node_ip, exc)
            continue

        ver_data = ver_resp.get("data") or {}
        st_data = st_resp.get("data") or {}
        apt_pkgs = apt_resp.get("data") or []
        apt_vers = apt_vers_resp.get("data") or []

        pve_ver = str(ver_data.get("version") or ver_data.get("release") or "")
        curr_kern = str((st_data.get("current-kernel") or {}).get("release") or "")
        if not curr_kern:
            kver = str(st_data.get("kversion") or "")
            m = re.search(r"Linux\s+(\S+)", kver)
            curr_kern = m.group(1) if m else ""

        # Check newest installed proxmox-kernel-* in /apt/versions vs running kernel
        installed_kernels: list[str] = []
        installed_pve_ver = pve_ver
        for v in apt_vers:
            pkg = str(v.get("Package") or "")
            vstr = str(v.get("Version") or "")
            if pkg == "pve-manager" and vstr:
                installed_pve_ver = vstr
            if pkg.startswith("proxmox-kernel-") and pkg.endswith("-pve-signed"):
                krel = pkg.removeprefix("proxmox-kernel-").removesuffix("-signed")
                installed_kernels.append(krel)
            if not curr_kern and v.get("RunningKernel"):
                curr_kern = str(v["RunningKernel"])

        installed_kern = curr_kern
        reboot_req = 0
        if installed_kernels and curr_kern:
            newest_k = sorted(installed_kernels)[-1]
            installed_kern = newest_k
            if newest_k != curr_kern and newest_k > curr_kern:
                reboot_req = 1

        pending_pkgs = []
        sec_count = 0
        for p in apt_pkgs:
            pname = str(p.get("Package") or "")
            orig = str(p.get("Origin") or "Debian")
            sec = is_security_pkg(pname, orig)
            if sec:
                sec_count += 1
            pending_pkgs.append(
                {
                    "name": pname,
                    "installed": str(p.get("OldVersion") or ""),
                    "available": str(p.get("Version") or ""),
                    "origin": orig,
                    "security": sec,
                }
            )
        pending_pkgs.sort(key=lambda x: (not x["security"], x["name"]))

        attrs = {
            "pve_release": str(ver_data.get("release") or ""),
            "repoid": str(ver_data.get("repoid") or ""),
            "node_ip": node_ip,
            "pending_packages": pending_pkgs[:80],
        }
        rows.append(
            {
                "subject_name": node,
                "target_name": node,
                "kind": "os",
                "platform": "proxmox",
                "is_lxc": 0,
                "running_version": f"PVE {pve_ver}",
                "installed_version": f"PVE {installed_pve_ver}",
                "nixpkgs_rev": "",
                "store_path": "",
                "running_kernel": curr_kern,
                "installed_kernel": installed_kern,
                "pending_count": len(apt_pkgs),
                "pending_security_count": sec_count,
                "reboot_required": reboot_req,
                "is_intermittent": 0,
                "probe_source": "pve-metric",
                "probe_version": "pve-api",
                "attributes": json.dumps(attrs, separators=(",", ":")),
                "observed_at": ts,
            }
        )
    return rows


def poll_pbs(pbs_env: dict[str, str], ts: str) -> list[dict[str, Any]]:
    endpoint = pbs_env.get("PBS_ENDPOINT", "").rstrip("/")
    user = pbs_env.get("PBS_USERNAME", "")
    tname = pbs_env.get("PBS_API_TOKEN_NAME", "")
    tval = pbs_env.get("PBS_API_TOKEN", "")
    if not (endpoint and user and tname and tval):
        return []

    auth = {"Authorization": f"PBSAPIToken={user}!{tname}:{tval}"}
    try:
        ver_resp = http_json(f"{endpoint}/api2/json/version", headers=auth, insecure=True, timeout=8)
        apt_resp = http_json(f"{endpoint}/api2/json/nodes/localhost/apt/update", headers=auth, insecure=True, timeout=10)
    except Exception as exc:
        LOG.warning("PBS poll failed: %s", exc)
        return []

    vdata = ver_resp.get("data") or {}
    pbs_ver = f"{vdata.get('version', '')}-{vdata.get('release', '')}".strip("-")
    apt_pkgs = apt_resp.get("data") or []
    pending_pkgs = []
    sec_count = 0
    for p in apt_pkgs:
        pname = str(p.get("Package") or "")
        orig = str(p.get("Origin") or "Debian")
        sec = is_security_pkg(pname, orig)
        if sec:
            sec_count += 1
        pending_pkgs.append(
            {
                "name": pname,
                "installed": str(p.get("OldVersion") or ""),
                "available": str(p.get("Version") or ""),
                "origin": orig,
                "security": sec,
            }
        )
    pending_pkgs.sort(key=lambda x: (not x["security"], x["name"]))

    return [
        {
            "subject_name": "backup-stack",
            "target_name": "backup-stack",
            "kind": "os",
            "platform": "debian",
            "is_lxc": 1,
            "running_version": f"PBS {pbs_ver}",
            "installed_version": f"PBS {pbs_ver}",
            "nixpkgs_rev": "",
            "store_path": "",
            "running_kernel": "",
            "installed_kernel": "",
            "pending_count": len(apt_pkgs),
            "pending_security_count": sec_count,
            "reboot_required": 0,
            "is_intermittent": 0,
            "probe_source": "pve-metric",
            "probe_version": "pbs-api",
            "attributes": json.dumps({"pending_packages": pending_pkgs[:80]}, separators=(",", ":")),
            "observed_at": ts,
        }
    ]


def poll_fleet_online(fleet_env: dict[str, str], fleet_url: str, ts: str) -> list[dict[str, Any]]:
    email = fleet_env.get("ADMIN_EMAIL", "")
    password = fleet_env.get("ADMIN_PASSWORD", "")
    if not (email and password):
        return []
    try:
        login = http_json(
            f"{fleet_url.rstrip('/')}/api/v1/fleet/login",
            headers={"Content-Type": "application/json"},
            body=json.dumps({"email": email, "password": password}).encode("utf-8"),
            method="POST",
            timeout=8,
        )
        token = login.get("token", "")
        if not token:
            return []
        hosts_resp = http_json(
            f"{fleet_url.rstrip('/')}/api/v1/fleet/hosts?per_page=100",
            headers={"Authorization": f"Bearer {token}"},
            timeout=10,
        )
    except Exception as exc:
        LOG.warning("Fleet poll failed: %s", exc)
        return []

    rows: list[dict[str, Any]] = []
    for h in hosts_resp.get("hosts") or []:
        if h.get("status") != "online":
            continue
        name = str(h.get("hostname") or "").strip()
        if not name or name == "backup-stack" or name.endswith("-nix"):
            continue
        plat_raw = str(h.get("platform") or "").lower()
        os_ver = str(h.get("os_version") or "")
        platform = (
            "macos"
            if plat_raw == "darwin"
            else "ubuntu"
            if "ubuntu" in os_ver.lower()
            else "fedora"
            if "fedora" in os_ver.lower()
            else "nixos"
            if "nixos" in plat_raw or "nixos" in os_ver.lower()
            else "debian"
        )
        # Fleet tracks macOS/workstations (NixOS hosts are tracked directly with
        # exact nixpkgs_rev + store_path via OTel/SSH; PBS via PBS API).
        if platform == "nixos" or name in ("backup-stack", "openbao-next", "intrusion-detection-stack"):
            continue
        rows.append(
            {
                "subject_name": name,
                "target_name": name,
                "kind": "macos-os" if platform == "macos" else "os",
                "platform": platform,
                "is_lxc": 0,
                "running_version": os_ver,
                "installed_version": os_ver,
                "nixpkgs_rev": "",
                "store_path": "",
                "running_kernel": "",
                "installed_kernel": "",
                "pending_count": int((h.get("issues") or {}).get("failing_policies_count") or 0),
                "pending_security_count": 0,
                "reboot_required": 0,
                "is_intermittent": 0,
                "probe_source": "fleet",
                "probe_version": str(h.get("osquery_version") or ""),
                "attributes": json.dumps({"fleet_id": h.get("id")}, separators=(",", ":")),
                "observed_at": ts,
            }
        )
    return rows


def poll_otel_and_vyos(ch: ClickHouseClient, cfg: dict[str, Any], ts: str) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    targets_cfg = cfg.get("targets") or {}

    # 1. VyOS router from vyos_exporter metrics / router_config_snapshots
    try:
        vy_rows = ch.query_rows(
            "SELECT anyLast(Attributes['revision']) AS rev, max(TimeUnix) AS last_ts "
            "FROM otel.otel_metrics_gauge "
            "WHERE TimeUnix >= now() - INTERVAL 6 HOUR AND MetricName = 'vyos_config_revision_info'"
        )
        if vy_rows and vy_rows[0].get("rev"):
            rev = str(vy_rows[0]["rev"])
            rows.append(
                {
                    "subject_name": "vyos-router",
                    "target_name": "vyos-router",
                    "kind": "vyos-image",
                    "platform": "vyos",
                    "is_lxc": 0,
                    "running_version": f"VyOS rolling (cfg {rev[:8]})",
                    "installed_version": f"VyOS rolling (cfg {rev[:8]})",
                    "nixpkgs_rev": "",
                    "store_path": "",
                    "running_kernel": "",
                    "installed_kernel": "",
                    "pending_count": 0,
                    "pending_security_count": 0,
                    "reboot_required": 0,
                    "is_intermittent": 0,
                    "probe_source": "vyos-metric",
                    "probe_version": "vyos-exporter",
                    "attributes": json.dumps({"config_revision": rev}, separators=(",", ":")),
                    "observed_at": ts,
                }
            )
    except Exception as exc:
        LOG.warning("VyOS metric query failed: %s", exc)

    # 2. Zero-daemon NixOS hosts emitting nixos.version / nixos.revision / nixos.kernel via existing otel-agent
    try:
        nix_rows = ch.query_rows(
            "SELECT ResourceAttributes['host.name'] AS host, "
            "anyLast(ResourceAttributes['nixos.version']) AS nix_ver, "
            "anyLast(ResourceAttributes['nixos.label']) AS nix_label, "
            "anyLast(ResourceAttributes['nixos.revision']) AS nix_rev, "
            "anyLast(ResourceAttributes['nixos.kernel']) AS nix_kern, "
            "anyLast(ResourceAttributes['os.description']) AS os_desc "
            "FROM otel.otel_logs "
            "WHERE Timestamp >= now() - INTERVAL 2 HOUR "
            "  AND ResourceAttributes['nixos.version'] != '' "
            "  AND ResourceAttributes['host.name'] != '' "
            "GROUP BY host LIMIT 100"
        )
        for r in nix_rows:
            host = str(r.get("host") or "").strip()
            if not host:
                continue
            target_key = "ids-stack" if host == "intrusion-detection-stack" else host
            tcfg = targets_cfg.get(target_key) or {}
            is_lxc = 1 if tcfg.get("is_lxc") else 0
            is_intermittent = 1 if (tcfg.get("is_intermittent") or tcfg.get("intermittent")) else 0
            nix_ver = str(r.get("nix_ver") or "")
            nix_label = str(r.get("nix_label") or "")
            nix_rev = str(r.get("nix_rev") or "")
            if not nix_rev and "." in nix_ver:
                cand = nix_ver.rsplit(".", 1)[-1]
                if re.fullmatch(r"[0-9a-f]{7,40}", cand):
                    nix_rev = cand
            nix_kern = str(r.get("nix_kern") or "")
            os_desc = str(r.get("os_desc") or "")
            running_kern = ""
            m = re.search(r"Linux\s+\S+\s+(\S+)", os_desc)
            if m:
                running_kern = m.group(1)
            elif nix_kern:
                running_kern = nix_kern
            reboot_req = 1 if (not is_lxc and running_kern and nix_kern and not running_kern.startswith(nix_kern)) else 0
            rows.append(
                {
                    "subject_name": target_key,
                    "target_name": target_key,
                    "kind": "nixos-generation",
                    "platform": "nixos",
                    "is_lxc": is_lxc,
                    "running_version": f"NixOS {nix_ver or nix_label}",
                    "installed_version": f"NixOS {nix_ver or nix_label}",
                    "nixpkgs_rev": nix_rev[:7],
                    "store_path": "",
                    "running_kernel": "" if is_lxc else running_kern,
                    "installed_kernel": "" if is_lxc else nix_kern,
                    "pending_count": 0,
                    "pending_security_count": 0,
                    "reboot_required": reboot_req,
                    "is_intermittent": is_intermittent,
                    "probe_source": "otel-metric",
                    "probe_version": "otel-agent",
                    "attributes": json.dumps({"os_description": os_desc, "nixos_label": nix_label}, separators=(",", ":")),
                    "observed_at": ts,
                }
            )
    except Exception as exc:
        LOG.warning("NixOS OTel attribute extraction failed: %s", exc)

    return rows


def poll_cloud_vps_metrics(ch: ClickHouseClient, cfg: dict[str, Any], ts: str) -> list[dict[str, Any]]:
    """Agentless continuous OS & kernel observation for cloud VPS hosts (link/vigilant/rama)
    via existing WireGuard node_exporter metrics already scraped into ClickHouse.
    Preserves recent SSH-swept pending package lists (within 48h) if OS & kernel match.
    """
    rows: list[dict[str, Any]] = []
    targets_cfg = cfg.get("targets") or {}
    try:
        os_rows = ch.query_rows(
            "SELECT Attributes['host'] AS host, "
            "anyLast(Attributes['pretty_name']) AS pretty_name, "
            "anyLast(Attributes['id']) AS os_id, "
            "anyLast(Attributes['version_id']) AS version_id, "
            "anyLast(Attributes['site']) AS site "
            "FROM otel.otel_metrics_gauge "
            "WHERE TimeUnix >= now() - INTERVAL 2 HOUR "
            "  AND MetricName = 'node_os_info' "
            "  AND Attributes['host'] IN ('link', 'vigilant', 'rama') "
            "GROUP BY host"
        )
        kern_rows = ch.query_rows(
            "SELECT Attributes['host'] AS host, "
            "anyLast(Attributes['release']) AS kern, "
            "anyLast(Attributes['machine']) AS arch "
            "FROM otel.otel_metrics_gauge "
            "WHERE TimeUnix >= now() - INTERVAL 2 HOUR "
            "  AND MetricName = 'node_uname_info' "
            "  AND Attributes['host'] IN ('link', 'vigilant', 'rama') "
            "GROUP BY host"
        )
        prev_ssh_rows = ch.query_rows(
            "SELECT subject_name, "
            "argMax(running_version, observed_at) AS running_version, "
            "argMax(running_kernel, observed_at) AS running_kernel, "
            "argMax(installed_kernel, observed_at) AS installed_kernel, "
            "argMax(pending_count, observed_at) AS pending_count, "
            "argMax(pending_security_count, observed_at) AS pending_security_count, "
            "argMax(reboot_required, observed_at) AS reboot_required, "
            "argMax(attributes, observed_at) AS attributes "
            "FROM estate_updates.observations "
            "WHERE observed_at >= now() - INTERVAL 48 HOUR "
            "  AND probe_version = 'agentless-ssh-sweep' "
            "  AND subject_name IN ('link', 'vigilant', 'rama') "
            "GROUP BY subject_name"
        )
    except Exception as exc:
        LOG.warning("Cloud VPS node_exporter query failed: %s", exc)
        return []

    kern_by_host = {str(r.get("host") or ""): r for r in kern_rows}
    prev_by_host = {str(r.get("subject_name") or ""): r for r in prev_ssh_rows}

    for r in os_rows:
        host = str(r.get("host") or "").strip()
        if host not in CLOUD_VPS_META:
            continue
        meta = CLOUD_VPS_META[host]
        tcfg = targets_cfg.get(host) or {}
        platform = str(tcfg.get("platform") or meta["platform"])
        pretty = str(r.get("pretty_name") or "").strip() or platform
        kinfo = kern_by_host.get(host) or {}
        running_kern = str(kinfo.get("kern") or "").strip()
        arch = str(kinfo.get("arch") or "").strip()
        site = str(r.get("site") or meta["site"]).strip()

        installed_kern = running_kern
        pending_count = 0
        pending_sec = 0
        reboot_req = 0
        attrs: dict[str, Any] = {
            "site": site,
            "wg_ip": meta["wg_ip"],
            "arch": arch,
            "os_id": str(r.get("os_id") or ""),
            "version_id": str(r.get("version_id") or ""),
        }

        prev = prev_by_host.get(host)
        if prev and str(prev.get("running_kernel") or "") == running_kern:
            pending_count = int(prev.get("pending_count") or 0)
            pending_sec = int(prev.get("pending_security_count") or 0)
            reboot_req = int(prev.get("reboot_required") or 0)
            if prev.get("installed_kernel"):
                installed_kern = str(prev["installed_kernel"])
            try:
                prev_attrs = json.loads(str(prev.get("attributes") or "{}"))
                if isinstance(prev_attrs, dict):
                    for k in ("ip", "pending_packages", "ssh_kex", "rosenpass_active"):
                        if k in prev_attrs:
                            attrs[k] = prev_attrs[k]
            except Exception:
                pass

        rows.append(
            {
                "subject_name": host,
                "target_name": host,
                "kind": "os",
                "platform": platform,
                "is_lxc": 0,
                "running_version": pretty,
                "installed_version": pretty,
                "nixpkgs_rev": "",
                "store_path": "",
                "running_kernel": running_kern,
                "installed_kernel": installed_kern,
                "pending_count": pending_count,
                "pending_security_count": pending_sec,
                "reboot_required": reboot_req,
                "is_intermittent": 0,
                "probe_source": "otel-metric",
                "probe_version": "wg-node-exporter",
                "attributes": json.dumps(attrs, separators=(",", ":")),
                "observed_at": ts,
            }
        )
    return rows


def sync_upstream_eol(ch: ClickHouseClient, ts: str, force: bool = False) -> int:
    if not force:
        try:
            fresh = ch.query_rows(
                "SELECT count() AS cnt FROM estate_updates.upstream WHERE observed_at >= now() - INTERVAL 12 HOUR"
            )
            if fresh and int(fresh[0].get("cnt", 0)) > 0:
                return 0
        except Exception:
            pass

    cache: dict[str, list[dict[str, Any]]] = {}
    rows: list[dict[str, Any]] = []
    for track_id, slug, cycle in ENDOFLIFE_TRACKS:
        if slug not in cache:
            try:
                data = http_json(f"https://endoflife.date/api/{slug}.json", timeout=10)
                cache[slug] = data if isinstance(data, list) else []
            except Exception as exc:
                LOG.warning("endoflife.date fetch failed for %s: %s", slug, exc)
                cache[slug] = []
        match = next((c for c in cache[slug] if str(c.get("cycle", "")) == cycle), None)
        if not match:
            continue
        latest = str(match.get("latest") or "")
        eol = match.get("eol")
        eol_date = str(eol)[:10] if isinstance(eol, str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(eol)[:10]) else None
        rows.append(
            {
                "track_id": track_id,
                "latest_version": latest,
                "latest_digest": "",
                "eol_date": eol_date,
                "source_url": f"https://endoflife.date/{slug}",
                "observed_at": ts,
            }
        )
    return ch.insert_rows("estate_updates.upstream", rows)


def sync_identity_history(ch: ClickHouseClient, ts: str) -> int:
    """Backfills metatron.identity_history from declared addresses + MAC/IP history (deduplicated)."""
    try:
        existing_rows = ch.query_rows(
            "SELECT toString(ip) AS ip, argMax(device_name, observed_at) AS device_name, argMax(mac, observed_at) AS mac "
            "FROM metatron.identity_history GROUP BY ip"
        )
        existing = {(str(r["ip"]), str(r["device_name"]), str(r["mac"])) for r in existing_rows}

        decl_rows = ch.query_rows(
            "SELECT replaceOne(prefix, '/32', '') AS ip, prefix, name, kind, zone, vlan, source "
            "FROM network.address_declared_current "
            "WHERE name != '' AND like(prefix, '%.%.%.%/32')"
        )
        mac_rows = ch.query_rows(
            "SELECT h.ip AS ip, argMax(h.mac, h.last_seen) AS mac, "
            "dictGetOrDefault('network.identity', 'label', toIPv4OrZero(h.ip), '') AS label, "
            "dictGetOrDefault('network.identity', 'zone', toIPv4OrZero(h.ip), 'LAN') AS zone, "
            "dictGetOrDefault('metatron.ieee_oui_dict', 'vendor', tuple(lower(substring(replaceAll(argMax(h.mac, h.last_seen), ':', ''), 1, 6))), '') AS vendor "
            "FROM network.mac_ip_history AS h "
            "WHERE h.ip != '' "
            "GROUP BY h.ip LIMIT 500"
        )
    except Exception as exc:
        LOG.warning("identity_history source query failed: %s", exc)
        return 0

    mac_by_ip = {str(r["ip"]): r for r in mac_rows}
    inserts: list[dict[str, Any]] = []
    seen_ips: set[str] = set()

    for d in decl_rows:
        ip = str(d.get("ip") or "").strip()
        name = str(d.get("name") or "").strip()
        if not ip or not name or "/" in ip:
            continue
        seen_ips.add(ip)
        m = mac_by_ip.get(ip) or {}
        mac = str(m.get("mac") or "")
        zone = str(d.get("zone") or m.get("zone") or "LAN")
        try:
            vlan_id = int(d.get("vlan") or 0)
        except (ValueError, TypeError):
            vlan_id = 0
        if (ip, name, mac) in existing:
            continue
        inserts.append(
            {
                "ip": ip,
                "prefix": str(d.get("prefix") or f"{ip}/32"),
                "mac": mac,
                "device_name": name,
                "label": name,
                "kind": str(d.get("kind") or "host"),
                "zone": zone,
                "vlan": vlan_id,
                "segment": zone,
                "vendor": str(m.get("vendor") or ""),
                "source": str(d.get("source") or "network.address_declared"),
                "tailscale_node_id": "",
                "valid_from": ts,
                "valid_to": None,
                "observed_at": ts,
            }
        )

    for ip, m in mac_by_ip.items():
        if ip in seen_ips:
            continue
        label = str(m.get("label") or "").strip()
        if not label or label == "unknown":
            continue
        mac = str(m.get("mac") or "")
        if (ip, label, mac) in existing:
            continue
        zone = str(m.get("zone") or "LAN")
        inserts.append(
            {
                "ip": ip,
                "prefix": f"{ip}/32",
                "mac": mac,
                "device_name": label,
                "label": label,
                "kind": "observed",
                "zone": zone,
                "vlan": 0,
                "segment": zone,
                "vendor": str(m.get("vendor") or ""),
                "source": "network.mac_ip_history",
                "tailscale_node_id": "",
                "valid_from": ts,
                "valid_to": None,
                "observed_at": ts,
            }
        )

    return ch.insert_rows("metatron.identity_history", inserts)


def main() -> int:
    ap = argparse.ArgumentParser(description="Agentless Metatron Estate Patch & Identity Sync")
    ap.add_argument("--clickhouse-url", default=os.environ.get("CLICKHOUSE_URL", "http://127.0.0.1:8123"))
    ap.add_argument("--clickhouse-user", default=os.environ.get("CLICKHOUSE_USER", "aether"))
    ap.add_argument("--clickhouse-password-file", default=os.environ.get("CLICKHOUSE_PASSWORD_FILE"))
    ap.add_argument("--pve-env-file", default="/run/secrets/pve-exporter.env")
    ap.add_argument("--pbs-env-file", default="/run/secrets/pbs-exporter.env")
    ap.add_argument("--fleet-env-file", default="/run/secrets/fleet-admin.env")
    ap.add_argument("--fleet-url", default="http://127.0.0.1:8084")
    ap.add_argument("--updates-config", default="")
    ap.add_argument("--flake-lock", default="")
    ap.add_argument("--force-policy", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    ch_pw = read_secret(args.clickhouse_password_file, "CLICKHOUSE_PASSWORD")
    ch = ClickHouseClient(args.clickhouse_url, args.clickhouse_user, ch_pw)
    for attempt in range(12):
        try:
            ch.execute("SELECT 1")
            break
        except Exception:
            if attempt == 11:
                raise
            time.sleep(2)
    ts = now_ch()

    updates_cfg = load_updates_config(args.updates_config)
    nixpkgs_rev = load_flake_nixpkgs_rev(args.flake_lock)

    pol_cnt, decl_cnt = sync_policy_and_declared(
        ch, updates_cfg, nixpkgs_rev, ts, force=args.force_policy
    )
    pve_rows = poll_proxmox_nodes(parse_env_file(args.pve_env_file), ts)
    pbs_rows = poll_pbs(parse_env_file(args.pbs_env_file), ts)
    fleet_rows = poll_fleet_online(parse_env_file(args.fleet_env_file), args.fleet_url, ts)
    otel_vyos_rows = poll_otel_and_vyos(ch, updates_cfg, ts)
    cloud_vps_rows = poll_cloud_vps_metrics(ch, updates_cfg, ts)

    all_obs = pve_rows + pbs_rows + fleet_rows + otel_vyos_rows + cloud_vps_rows
    obs_cnt = ch.insert_rows("estate_updates.observations", all_obs)
    up_cnt = sync_upstream_eol(ch, ts, force=args.force_policy)
    id_cnt = sync_identity_history(ch, ts)

    summary = {
        "timestamp": ts,
        "policy_rows": pol_cnt,
        "declared_rows": decl_cnt,
        "observations_inserted": obs_cnt,
        "proxmox_nodes": len(pve_rows),
        "pbs_hosts": len(pbs_rows),
        "fleet_online_hosts": len(fleet_rows),
        "otel_and_vyos_hosts": len(otel_vyos_rows),
        "cloud_vps_hosts": len(cloud_vps_rows),
        "upstream_rows": up_cnt,
        "identity_history_rows": id_cnt,
    }
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
