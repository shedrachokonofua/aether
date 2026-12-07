#!/usr/bin/env python3
"""100% Agentless Read-Only SSH Patch & Closure Sweep for Home LAN & Cloud VPS Hosts.

Collects live OS version, NixOS nixpkgs_rev, /run/current-system vs /run/booted-system,
running vs installed kernel (skipping kernels on Proxmox LXCs per C4), cached DNF
updates on Fedora (`gitlab`) and Amazon Linux 2023 (`link`), and cached APT updates +
`/var/run/reboot-required` on Debian (`vigilant`) and Ubuntu (`rama`), with ZERO
daemons installed on any guest.

Writes observations directly into ClickHouse `estate_updates.observations` via SSH to
monitoring-stack.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import json
import logging
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

LOG = logging.getLogger("metatron-sweep-hosts")

SECURITY_PKG_PREFIXES = (
    "linux-image",
    "linux-headers",
    "kernel",
    "openssl",
    "libssl",
    "openssh",
    "libc6",
    "glibc",
    "systemd",
    "libsystemd",
    "libpam-systemd",
    "libnss-systemd",
    "sudo",
    "curl",
    "libcurl",
    "ca-certificates",
    "gnupg",
    "gnutls",
    "libgnutls",
    "krb5",
    "zlib",
    "xz",
    "python3",
    "crowdsec",
    "cloudflared",
    "caddy",
    "libnftables",
    "nftables",
    "wireguard",
)

# Exact IPs from config/vm.yml:
# (subject_name, ip, ssh_user, platform, is_lxc, is_intermittent, key_rel_path)
LAN_HOSTS: list[tuple[str, str, str, str, int, int, str]] = [
    # NixOS VMs & LXCs
    ("adguard", "192.168.2.236", "aether", "nixos", 1, 0, ""),
    ("adguard-secondary", "192.168.2.237", "aether", "nixos", 1, 0, ""),
    ("bastion", "10.0.2.10", "aether", "nixos", 1, 0, ""),
    ("estate-scanner", "10.0.2.13", "aether", "nixos", 1, 0, ""),
    ("home-gateway-stack", "10.0.2.2", "aether", "nixos", 0, 0, ""),
    ("ids-stack", "10.0.2.7", "aether", "nixos", 0, 0, ""),
    ("iot-management-stack", "10.0.3.9", "aether", "nixos", 0, 0, ""),
    ("keycloak", "10.0.2.8", "aether", "nixos", 1, 0, ""),
    ("management-stack", "192.168.2.241", "aether", "nixos", 0, 0, ""),
    ("monitoring-stack", "10.0.2.3", "aether", "nixos", 0, 0, ""),
    ("network-file-server", "10.0.2.4", "aether", "nixos", 1, 0, ""),
    ("nix-builder", "10.0.2.12", "aether", "nixos", 0, 1, ""),
    ("notifications-stack", "10.0.2.6", "aether", "nixos", 0, 0, ""),
    ("openbao", "10.0.2.9", "aether", "nixos", 1, 0, ""),
    ("seaweedfs", "10.0.2.11", "aether", "nixos", 1, 0, ""),
    ("step-ca", "192.168.2.235", "aether", "nixos", 1, 0, ""),
    # Non-NixOS Linux VMs
    ("gitlab", "10.0.3.7", "aether", "fedora", 0, 0, ""),
]

# Cloud VPS hosts resolved dynamically from secrets/tf-outputs.json:
# (subject_name, tf_output_key, ssh_user, platform, key_rel_path, site, wg_ip)
CLOUD_VPS_SPECS: list[tuple[str, str, str, str, str, str, str]] = [
    ("link", "aws_public_gateway_ip", "ec2-user", "al2023", "secrets/public_gateway_private_key.pem", "aws", "10.1.0.10"),
    ("vigilant", "google_uptime_monitor_ip", "debian", "debian", "secrets/uptime_monitor_private_key.pem", "gcp", "10.2.0.10"),
    ("rama", "oci_a1_ip", "ubuntu", "ubuntu", "secrets/oci_a1_private_key.pem", "oci", "10.3.0.10"),
]

REMOTE_CMD = r"""
set +e
echo "---OS_RELEASE---"
cat /etc/os-release 2>/dev/null
echo "---META---"
echo "UNAME=$(uname -r 2>/dev/null)"
echo "ARCH=$(uname -m 2>/dev/null)"
echo "CUR_SYS=$(readlink -f /run/current-system 2>/dev/null)"
echo "BOOT_SYS=$(readlink -f /run/booted-system 2>/dev/null)"
echo "CUR_KERN=$(readlink -f /run/current-system/kernel 2>/dev/null)"
echo "BOOT_KERN=$(readlink -f /run/booted-system/kernel 2>/dev/null)"
echo "REBOOT_FILE=$(test -f /var/run/reboot-required && echo 1 || echo 0)"
echo "SSH_KEX=$(sudo -n sshd -T 2>/dev/null | awk '$1=="kexalgorithms"{split($2,a,","); print a[1]; exit}')"
echo "ROSENPASS=$(systemctl is-active rosenpass 2>/dev/null || echo inactive)"
if command -v dnf >/dev/null 2>&1; then
  echo "---DNF_SEC---"
  dnf -C -q updateinfo list --security --available 2>/dev/null | head -n 100
  echo "---DNF_ALL---"
  dnf -C -q check-update 2>/dev/null | grep -E '^[A-Za-z0-9_.+-]+\.[A-Za-z0-9_]+\s' | head -n 120
  echo "---RPM_KERN---"
  (rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null; rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null) | grep -v "is not installed" | sort -V | tail -n 1
fi
if command -v apt >/dev/null 2>&1; then
  echo "---APT_UPG---"
  apt list --upgradable 2>/dev/null | grep -v '^Listing' | head -n 120
  echo "---DPKG_KERN---"
  dpkg-query -W -f='${Status}\t${Package}\n' 'linux-image-[0-9]*' 2>/dev/null | awk -F'\t' '$1=="install ok installed"{sub(/^linux-image-/,"",$2); print $2}' | sort -V | tail -n 1
fi
"""


def now_ch() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.000")


def extract_kernel_from_nix_path(path: str) -> str:
    m = re.search(r"-linux-([0-9]+\.[0-9]+[^/]*)/", path)
    return m.group(1) if m else ""


def is_security_pkg(pkg_name: str, origin: str) -> bool:
    orig_l = origin.lower()
    if "security" in orig_l:
        return True
    name_l = pkg_name.lower()
    return any(name_l.startswith(pfx) for pfx in SECURITY_PKG_PREFIXES)


def load_cloud_vps_hosts(repo_root: Path) -> list[tuple[str, str, str, str, int, int, str, dict[str, str]]]:
    tf_path = repo_root / "secrets" / "tf-outputs.json"
    if not tf_path.is_file():
        LOG.info("secrets/tf-outputs.json not found at %s; skipping cloud VPS sweep", tf_path)
        return []
    try:
        tf = json.loads(tf_path.read_text(encoding="utf-8"))
    except Exception as exc:
        LOG.warning("Failed parsing %s: %s", tf_path, exc)
        return []

    out: list[tuple[str, str, str, str, int, int, str, dict[str, str]]] = []
    for subject, tf_key, user, platform, key_rel, site, wg_ip in CLOUD_VPS_SPECS:
        entry = tf.get(tf_key)
        ip = str(entry.get("value") if isinstance(entry, dict) else (entry or "")).strip()
        key_path = repo_root / key_rel
        if not ip:
            LOG.warning("[%s] missing %s in tf-outputs.json", subject, tf_key)
            continue
        if not key_path.is_file():
            LOG.warning("[%s] SSH key missing at %s", subject, key_path)
            continue
        out.append((subject, ip, user, platform, 0, 0, str(key_path), {"site": site, "wg_ip": wg_ip}))
    return out


def probe_host(
    item: tuple[str, str, str, str, int, int, str, dict[str, str]],
    ts: str,
) -> dict[str, Any] | None:
    subject, ip, user, platform, is_lxc, is_intermittent, key_path, extra_meta = item
    cmd = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=6",
        "-o",
        "StrictHostKeyChecking=accept-new",
    ]
    if key_path:
        cmd.extend(["-i", key_path])
    cmd.extend([f"{user}@{ip}", REMOTE_CMD])

    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=25)
    except Exception as exc:
        LOG.warning("[%s] ssh failed: %s", subject, exc)
        return None
    if proc.returncode != 0 and "---OS_RELEASE---" not in proc.stdout:
        LOG.warning("[%s] (%s) unreachable: %s", subject, ip, proc.stderr.strip()[:120])
        return None

    sections: dict[str, list[str]] = {}
    cur = ""
    for line in proc.stdout.splitlines():
        if line.startswith("---") and line.endswith("---"):
            cur = line.strip("-")
            sections[cur] = []
        elif cur:
            sections[cur].append(line)

    os_rel: dict[str, str] = {}
    for ln in sections.get("OS_RELEASE", []):
        if "=" in ln:
            k, v = ln.split("=", 1)
            os_rel[k.strip()] = v.strip().strip('"')

    meta: dict[str, str] = {}
    for ln in sections.get("META", []):
        if "=" in ln:
            k, v = ln.split("=", 1)
            meta[k.strip()] = v.strip()

    running_kern = "" if is_lxc else meta.get("UNAME", "")
    installed_kern = running_kern
    reboot_req = 1 if (not is_lxc and meta.get("REBOOT_FILE") == "1") else 0
    pending_count = 0
    pending_sec = 0
    pending_pkgs: list[dict[str, Any]] = []
    nixpkgs_rev = ""
    store_path = ""
    running_ver = os_rel.get("PRETTY_NAME") or os_rel.get("VERSION_ID") or platform
    installed_ver = running_ver

    attrs: dict[str, Any] = {"ip": ip}
    attrs.update(extra_meta)
    if meta.get("ARCH"):
        attrs["arch"] = meta["ARCH"]
    if meta.get("SSH_KEX"):
        attrs["ssh_kex"] = meta["SSH_KEX"]
    if subject == "link":
        attrs["rosenpass_active"] = meta.get("ROSENPASS") == "active"

    if platform == "nixos":
        build_id = os_rel.get("BUILD_ID", "")
        ver_id = os_rel.get("VERSION_ID", "")
        store_path = meta.get("CUR_SYS", "")
        boot_sys = meta.get("BOOT_SYS", "")
        if build_id:
            running_ver = f"NixOS {build_id}"
            installed_ver = running_ver
            parts = build_id.split(".")
            if len(parts) >= 3 and re.fullmatch(r"[0-9a-f]{7,40}", parts[-1]):
                nixpkgs_rev = parts[-1][:7]
        elif ver_id:
            running_ver = f"NixOS {ver_id}"
            installed_ver = running_ver
        if not is_lxc:
            cur_k_path = meta.get("CUR_KERN", "")
            boot_k_path = meta.get("BOOT_KERN", "")
            k_inst = extract_kernel_from_nix_path(cur_k_path)
            if k_inst:
                installed_kern = k_inst
            if cur_k_path and boot_k_path and cur_k_path != boot_k_path:
                reboot_req = 1
        attrs["booted_system"] = boot_sys
        attrs["support_end"] = os_rel.get("SUPPORT_END", "")
        kind = "nixos-generation"
    elif platform in ("fedora", "al2023"):
        kind = "os"
        sec_pkgs: set[str] = set()
        for ln in sections.get("DNF_SEC", []):
            parts = ln.split()
            if len(parts) >= 3:
                pkg = parts[2].rsplit("-", 2)[0]
                sec_pkgs.add(pkg)
                pending_pkgs.append(
                    {
                        "name": pkg,
                        "installed": "",
                        "available": parts[2],
                        "origin": f"{platform.upper()}-Security ({parts[0]})",
                        "security": True,
                    }
                )
        for ln in sections.get("DNF_ALL", []):
            parts = ln.split()
            if len(parts) >= 2:
                pname = parts[0].split(".")[0]
                origin = parts[2] if len(parts) > 2 else platform
                if pname not in sec_pkgs:
                    is_sec = is_security_pkg(pname, origin)
                    if is_sec:
                        sec_pkgs.add(pname)
                    pending_pkgs.append(
                        {
                            "name": pname,
                            "installed": "",
                            "available": parts[1],
                            "origin": origin,
                            "security": is_sec,
                        }
                    )
        pending_pkgs.sort(key=lambda x: (not x["security"], x["name"]))
        pending_sec = sum(1 for p in pending_pkgs if p["security"])
        pending_count = len(pending_pkgs)
        rpm_k = (sections.get("RPM_KERN") or [""])[0].strip()
        if rpm_k:
            installed_kern = rpm_k
            if running_kern and rpm_k != running_kern:
                reboot_req = 1
        attrs["pending_packages"] = pending_pkgs[:80]
    elif platform in ("debian", "ubuntu"):
        kind = "os"
        # Format: pkg/suite1,suite2 avail_ver arch [upgradable from: cur_ver]
        apt_re = re.compile(
            r"^([^/\s]+)/(\S+)\s+(\S+)\s+\S+\s+\[upgradable from:\s+([^\]]+)\]"
        )
        for ln in sections.get("APT_UPG", []):
            m = apt_re.match(ln.strip())
            if not m:
                continue
            pname, suites, avail, cur_v = m.groups()
            is_sec = is_security_pkg(pname, suites)
            pending_pkgs.append(
                {
                    "name": pname,
                    "installed": cur_v.strip(),
                    "available": avail.strip(),
                    "origin": suites.strip(),
                    "security": is_sec,
                }
            )
        pending_pkgs.sort(key=lambda x: (not x["security"], x["name"]))
        pending_sec = sum(1 for p in pending_pkgs if p["security"])
        pending_count = len(pending_pkgs)
        dpkg_k = (sections.get("DPKG_KERN") or [""])[0].strip()
        if dpkg_k:
            installed_kern = dpkg_k
            if running_kern and dpkg_k != running_kern and not running_kern.startswith(dpkg_k):
                reboot_req = 1
        attrs["pending_packages"] = pending_pkgs[:80]
    else:
        kind = "os"

    return {
        "subject_name": subject,
        "target_name": subject,
        "kind": kind,
        "platform": platform,
        "is_lxc": is_lxc,
        "running_version": running_ver,
        "installed_version": installed_ver,
        "nixpkgs_rev": nixpkgs_rev,
        "store_path": store_path,
        "running_kernel": running_kern,
        "installed_kernel": installed_kern,
        "pending_count": pending_count,
        "pending_security_count": pending_sec,
        "reboot_required": reboot_req,
        "is_intermittent": is_intermittent,
        "probe_source": "otel-metric",
        "probe_version": "agentless-ssh-sweep",
        "attributes": json.dumps(attrs, separators=(",", ":")),
        "observed_at": ts,
    }


def main() -> int:
    default_root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description="Agentless SSH patch sweep for LAN & Cloud VPS hosts")
    ap.add_argument("--monitoring-stack-ssh", default="aether@10.0.2.3")
    ap.add_argument("--repo-root", default=str(default_root))
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s: %(message)s")
    ts = now_ch()

    all_targets: list[tuple[str, str, str, str, int, int, str, dict[str, str]]] = [
        (*h, {}) for h in LAN_HOSTS
    ]
    all_targets.extend(load_cloud_vps_hosts(Path(args.repo_root)))

    rows: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
        futs = {pool.submit(probe_host, h, ts): h[0] for h in all_targets}
        for fut in concurrent.futures.as_completed(futs):
            res = fut.result()
            if res:
                rows.append(res)

    rows.sort(key=lambda r: r["subject_name"])
    LOG.info("Swept %d/%d hosts cleanly", len(rows), len(all_targets))

    if args.dry_run:
        for r in rows:
            print(
                f"{r['subject_name']:24s} {r['platform']:8s} lxc={r['is_lxc']} "
                f"ver={r['running_version']:34s} rev={r['nixpkgs_rev']:8s} "
                f"kern={r['running_kernel']:28s} pend={r['pending_count']}/{r['pending_security_count']} reboot={r['reboot_required']}"
            )
        return 0

    if not rows:
        LOG.error("No hosts swept; aborting ClickHouse insert")
        return 1

    payload = "\n".join(json.dumps(r, separators=(",", ":")) for r in rows) + "\n"
    insert_cmd = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=10",
        args.monitoring_stack_ssh,
        "sudo podman exec -i clickhouse clickhouse-client --user aether "
        "--query 'INSERT INTO estate_updates.observations FORMAT JSONEachRow'",
    ]
    proc = subprocess.run(insert_cmd, input=payload, text=True, capture_output=True, timeout=30)
    if proc.returncode != 0:
        LOG.error("ClickHouse insert failed: %s", proc.stderr)
        return 1
    LOG.info("Inserted %d live host observations into estate_updates.observations", len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
