#!/usr/bin/env python3
"""Declared address inventory for the home network, published to ClickHouse.

Reads what the repo already declares about home addresses and emits one row
per address or prefix:

  config/vm.yml                           VM, LXC, Talos node and gateway addresses
  ansible/inventory/hosts.yml             inventory names and the Proxmox hosts
  ansible/playbooks/home_router/
    configure_router.yml                  VLAN interfaces, firewall zones, DHCP
                                          static mappings (READ ONLY: parsed as
                                          text, the router is never contacted)
  config/technitium-settings.json         DNS A records (kept as aliases)
  tofu/home/talos_cluster.tf              Talos / Cilium virtual IPs
  tofu/home/kubernetes/{qbittorrent,pop}.tf   pod and service CIDRs

With --publish the rows go to network.address_declared as ONE insert, so the
view network.address_declared_current (latest published_at) never shows half a
snapshot. Publishing follows scripts/router-drift.py --publish-declared: the
ClickHouse admin HTTP endpoint, password from the environment.

  task publish:address-inventory        render + publish
  ./scripts/address-inventory.py        print the rows as a table (no network)
  ./scripts/address-inventory.py --json print them as JSON lines
  ./scripts/address-inventory.py --publish-oui [FILE]
                                        load network.oui_vendor from an
                                        nmap-mac-prefixes file (default: fetch
                                        the nmap project's copy of the IEEE
                                        registry)
"""
from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import ipaddress
import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parent.parent
VM_YML = REPO / "config/vm.yml"
HOSTS_YML = REPO / "ansible/inventory/hosts.yml"
ROUTER_PLAY = REPO / "ansible/playbooks/home_router/configure_router.yml"
TECHNITIUM = REPO / "config/technitium-settings.json"
TALOS_TF = REPO / "tofu/home/talos_cluster.tf"
QBIT_TF = REPO / "tofu/home/kubernetes/qbittorrent.tf"
POP_TF = REPO / "tofu/home/kubernetes/pop.tf"

OUI_URL = "https://raw.githubusercontent.com/nmap/nmap/master/nmap-mac-prefixes"

# config/vm.yml does not say whether a guest is a VM or an LXC container. This
# is the set of LXC keys; check it with `pvesh get /cluster/resources --type vm`
# on any Proxmox node (type "lxc"). Verified 2026-12-04.
LXC_KEYS = {
    "nfs", "backup_stack", "bastion", "seaweedfs", "keycloak", "step_ca",
    "openbao", "adguard", "adguard_secondary", "estate_scanner",
}

# The Gigahub LAN is the router's eth0 side; the router playbook gives eth0's
# zone but not its prefix (the address comes from the Gigahub), so the prefix
# is derived from config/vm.yml gateway.gigahub (a /24).
MGMT_IFACE = "eth0"

COLUMNS = ["prefix", "name", "kind", "zone", "vlan", "segment", "mac", "node",
           "vmid", "aliases", "source", "ref"]


def row(prefix, name, kind, source, ref="", zone="", vlan=0, segment="",
        mac="", node="", vmid=0, aliases=None):
    return {
        "prefix": prefix, "name": name, "kind": kind, "zone": zone,
        "vlan": int(vlan), "segment": segment, "mac": mac.lower(),
        "node": node, "vmid": int(vmid or 0), "aliases": sorted(set(aliases or [])),
        "source": source, "ref": ref,
    }


def host_prefix(ip: str) -> str:
    return f"{ipaddress.ip_address(ip)}/32"


# ---------------------------------------------------------------- router ----

def parse_router(vm: dict) -> tuple[list[dict], list[dict]]:
    """(subnet rows + router interface rows, DHCP static-mapping rows)."""
    text = ROUTER_PLAY.read_text()
    lines = [m.group(1) for m in re.finditer(r"^\s*-\s+(set .+?)\s*$", text, re.M)]
    src = "ansible/playbooks/home_router/configure_router.yml"

    iface_desc, iface_addr, vif_desc, vif_addr = {}, {}, {}, {}
    zone_of_iface = {}
    for l in lines:
        m = re.match(r"set interfaces ethernet (\S+) vif (\d+) description \"?([^\"]+?)\"?$", l)
        if m:
            vif_desc[(m[1], int(m[2]))] = m[3]
        m = re.match(r"set interfaces ethernet (\S+) vif (\d+) address (\S+)$", l)
        if m:
            vif_addr[(m[1], int(m[2]))] = m[3]
        m = re.match(r"set interfaces wireguard (\S+) address (\S+)$", l)
        if m:
            iface_addr[m[1]] = m[2]
        m = re.match(r"set interfaces wireguard (\S+) description '?(.+?)'?$", l)
        if m:
            iface_desc[m[1]] = "wireguard"
        m = re.match(r"set firewall zone (\S+) member interface (\S+)$", l)
        if m:
            zone_of_iface[m[2]] = m[1]

    out = []
    for (eth, vid), cidr in sorted(vif_addr.items()):
        iface = ipaddress.ip_interface(cidr)
        seg = vif_desc.get((eth, vid), f"vlan{vid}")
        zone = zone_of_iface.get(f"{eth}.{vid}", "")
        out.append(row(str(iface.network), "", "subnet", src, ref=f"{eth}.{vid}",
                       zone=zone, vlan=vid, segment=seg))
        out.append(row(host_prefix(str(iface.ip)), f"router-{seg.lower()}", "router_interface",
                       src, ref=f"{eth}.{vid}", zone=zone, vlan=vid, segment=seg,
                       aliases=[f"gateway of {seg}"]))
    for ifname, cidr in iface_addr.items():
        iface = ipaddress.ip_interface(cidr)
        out.append(row(host_prefix(str(iface.ip)), f"router-{ifname}", "router_interface",
                       src, ref=ifname, zone=zone_of_iface.get(ifname, ""),
                       segment="WireGuard fabric"))

    # Gigahub LAN (MGMT zone).
    gw = vm["router"]["gateway"]["gigahub"]
    mgmt_net = str(ipaddress.ip_network(f"{gw}/24", strict=False))
    mgmt_zone = zone_of_iface.get(MGMT_IFACE, "")
    out.append(row(mgmt_net, "", "subnet", "config/vm.yml", ref=f"{MGMT_IFACE} (gateway.gigahub)",
                   zone=mgmt_zone, segment="Gigahub LAN"))
    out.append(row(host_prefix(gw), "gigahub", "gateway", "config/vm.yml",
                   ref="router.gateway.gigahub", zone=mgmt_zone, segment="Gigahub LAN"))

    static = []
    maps = {}
    for l in lines:
        m = re.match(r'set service dhcp-server shared-network-name (\S+) subnet (\S+) '
                     r'static-mapping (\S+) (mac|ip-address) "?([^"]+?)"?$', l)
        if m:
            maps.setdefault((m[1], m[2], m[3]), {})[m[4]] = m[5]
    for (net, subnet, name), kv in sorted(maps.items()):
        if "ip-address" in kv:
            static.append(row(host_prefix(kv["ip-address"]), name, "dhcp_static", src,
                              ref=f"dhcp-server {net} {subnet}", mac=kv.get("mac", "")))
    return out, static


# --------------------------------------------------------------- vm.yml ----

def parse_vm(vm: dict) -> list[dict]:
    out = []
    for key, g in vm.items():
        if not isinstance(g, dict) or "ip" not in g:
            continue
        ips = g["ip"] if isinstance(g["ip"], dict) else {"": g["ip"]}
        if key.startswith("talos_"):
            kind = "k8s_node"
        elif key in LXC_KEYS:
            kind = "lxc"
        else:
            kind = "vm"
        for net, ip in ips.items():
            aliases = [key] + ([f"{key}.ip.{net}"] if net else [])
            if key == "router":
                kind_i = "router_interface"
            else:
                kind_i = kind
            out.append(row(
                host_prefix(ip), g.get("name", key), kind_i, "config/vm.yml",
                ref=f"{key}.ip" + (f".{net}" if net else ""),
                node=g.get("node", ""), vmid=g.get("id", 0), aliases=aliases))
            if kind == "k8s_node":
                out[-1]["segment"] = (g.get("role", "") +
                                      (f" ({g['model']})" if g.get("model") else ""))
    return out


_VM_REF = re.compile(r"^\{\{\s*vm\.([a-z0-9_]+)\.ip(?:\.([a-z0-9_]+))?\s*\}\}$")


def parse_inventory(vm: dict) -> list[dict]:
    """Inventory hostnames. Literal IPs (the Proxmox hosts) become rows of
    their own; `{{ vm.x.ip }}` references add the inventory hostname as an alias
    to the matching vm.yml row."""
    inv = yaml.safe_load(HOSTS_YML.read_text())
    out = []

    def walk(group):
        for name, h in (group.get("hosts") or {}).items():
            yield name, (h or {})
        for child in (group.get("children") or {}).values():
            yield from walk(child)

    for name, h in walk(inv["all"]):
        ah = str(h.get("ansible_host", ""))
        if re.fullmatch(r"\d+\.\d+\.\d+\.\d+", ah):
            out.append(row(host_prefix(ah), name, "proxmox_host", "ansible/inventory/hosts.yml",
                           ref=name, aliases=[name]))
            continue
        m = _VM_REF.match(ah)
        if m:
            g = vm.get(m[1], {})
            ip = g.get("ip")
            if isinstance(ip, dict):
                ip = ip.get(m[2] or "")
            if ip:
                out.append(row(host_prefix(ip), "", "alias", "ansible/inventory/hosts.yml",
                               ref=f"{name}", aliases=[name]))
    return out


def parse_virtual_ips() -> list[dict]:
    out = []
    for m in re.finditer(r'^\s*talos_(\w+?)_vip\s*=\s*"(\d+\.\d+\.\d+\.\d+)"\s*#\s*(.+)$',
                         TALOS_TF.read_text(), re.M):
        out.append(row(host_prefix(m[2]), f"talos-{m[1]}-vip", "virtual_ip",
                       "tofu/home/talos_cluster.tf", ref=m[3].strip(), aliases=[m[3].strip()]))
    if not out:
        raise SystemExit("no talos_*_vip locals found in tofu/home/talos_cluster.tf")
    return out


def parse_k8s_cidrs() -> list[dict]:
    pod = re.search(r'cluster_pod_cidr\s*=\s*"([\d./]+)"', QBIT_TF.read_text())
    svc = re.search(r'services\s*=\s*\["([\d./]+)"\]', POP_TF.read_text())
    if not pod or not svc:
        raise SystemExit("pod/service CIDR not found in tofu/home/kubernetes/{qbittorrent,pop}.tf")
    return [
        row(pod[1], "", "pod_network", "tofu/home/kubernetes/qbittorrent.tf",
            ref="cluster_pod_cidr", zone="PODS", segment="Kubernetes pods"),
        row(svc[1], "", "service_network", "tofu/home/kubernetes/pop.tf",
            ref="pop_webhook_cidrs.services", zone="PODS", segment="Kubernetes services"),
    ]


def parse_dns() -> list[dict]:
    """A records become aliases of the address they point to (wildcards are
    skipped: they say nothing about one host)."""
    out = []
    for z in json.loads(TECHNITIUM.read_text()).get("zones", []):
        for r in z.get("records", []):
            if r.get("type") == "A" and not r["domain"].startswith("*"):
                out.append(row(host_prefix(r["ipAddress"]), "", "alias",
                               "config/technitium-settings.json", ref=r["domain"],
                               aliases=[r["domain"]]))
    return out


def with_zones(rows: list[dict]) -> list[dict]:
    """Fill zone/vlan/segment of host rows from the declared subnets."""
    subnets = [(ipaddress.ip_network(r["prefix"]), r) for r in rows if r["kind"] == "subnet"]
    for r in rows:
        if r["kind"] == "subnet" or r["zone"]:
            continue
        net = ipaddress.ip_network(r["prefix"])
        best = None
        for sn, sr in subnets:
            if net.subnet_of(sn) and (best is None or sn.prefixlen > best[0].prefixlen):
                best = (sn, sr)
        if best:
            r["zone"], r["vlan"] = best[1]["zone"], best[1]["vlan"]
            r["segment"] = r["segment"] or best[1]["segment"]
    return rows


def merge_aliases(rows: list[dict]) -> list[dict]:
    """Rows with the same prefix and no name (aliases) fold into the named row;
    when several named rows share a prefix the first declaration order wins and
    the others become aliases."""
    order = ["router_interface", "k8s_node", "vm", "lxc", "proxmox_host", "gateway",
             "dhcp_static", "virtual_ip", "subnet", "pod_network", "service_network", "alias"]
    by = {}
    for r in rows:
        by.setdefault(r["prefix"], []).append(r)
    out = []
    for prefix, group in by.items():
        group.sort(key=lambda r: (r["name"] == "", order.index(r["kind"])))
        head = dict(group[0])
        aliases = set(head["aliases"])
        for other in group[1:]:
            aliases.update(other["aliases"])
            if other["name"] and other["name"] != head["name"]:
                aliases.add(other["name"])
            if not head["mac"] and other["mac"]:
                head["mac"] = other["mac"]
            if head["name"] == "" and other["name"]:
                head["name"] = other["name"]
        if head["kind"] == "alias":
            # an A record or inventory name for an address nothing else declares
            head["name"] = head["name"] or (sorted(aliases)[0] if aliases else "")
        head["aliases"] = sorted(a for a in aliases if a and a != head["name"])
        head["source"] = " + ".join(sorted({r["source"] for r in group}))
        out.append(head)
    return sorted(out, key=lambda r: (ipaddress.ip_network(r["prefix"]).network_address,
                                      ipaddress.ip_network(r["prefix"]).prefixlen))


def build() -> list[dict]:
    vm = yaml.safe_load(VM_YML.read_text())
    router_rows, static_rows = parse_router(vm)
    rows = (router_rows + static_rows + parse_vm(vm) + parse_inventory(vm)
            + parse_virtual_ips() + parse_k8s_cidrs() + parse_dns())
    return merge_aliases(with_zones(rows))


# ------------------------------------------------------------ clickhouse ----

def ch_post(sql_and_body: str) -> None:
    url = os.environ.get("CH_URL", "https://clickhouse.home.shdr.ch")
    user = os.environ.get("CH_USER", "aether")
    pw = os.environ.get("CH_ADMIN_PASSWORD")
    if not pw:
        print("ERROR: CH_ADMIN_PASSWORD not set (sops clickhouse.password)", file=sys.stderr)
        sys.exit(2)
    auth = base64.b64encode(f"{user}:{pw}".encode()).decode()
    req = urllib.request.Request(url, data=sql_and_body.encode(),
                                 headers={"Authorization": f"Basic {auth}"})
    with urllib.request.urlopen(req, timeout=120):
        pass


def publish(rows: list[dict]) -> None:
    try:
        git_sha = subprocess.run(["git", "rev-parse", "--short", "HEAD"], capture_output=True,
                                 text=True, cwd=str(REPO)).stdout.strip() or "unknown"
    except Exception:
        git_sha = "unknown"
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    body = "\n".join(json.dumps({**r, "published_at": now, "git_sha": git_sha}) for r in rows)
    ch_post("INSERT INTO network.address_declared "
            "(published_at, git_sha, prefix, name, kind, zone, vlan, segment, mac, node, vmid, "
            "aliases, source, ref) FORMAT JSONEachRow\n" + body)
    digest = hashlib.sha256(body.encode()).hexdigest()[:16]
    print(f"published {len(rows)} declared addresses: git={git_sha} published_at={now} "
          f"-> network.address_declared ({digest})")


def publish_oui(path: str | None) -> None:
    if path:
        text = Path(path).read_text()
    else:
        with urllib.request.urlopen(OUI_URL, timeout=60) as r:
            text = r.read().decode("utf-8", "replace")
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    rows = []
    for line in text.splitlines():
        if line.startswith("#") or not line.strip():
            continue
        oui, _, vendor = line.partition(" ")
        if re.fullmatch(r"[0-9A-Fa-f]{6}", oui):
            rows.append(json.dumps({"oui": oui.lower(), "vendor": vendor.strip(), "loaded_at": now}))
    if len(rows) < 10000:
        raise SystemExit(f"only {len(rows)} OUI rows parsed; refusing to publish")
    ch_post("INSERT INTO network.oui_vendor (oui, vendor, loaded_at) FORMAT JSONEachRow\n"
            + "\n".join(rows))
    print(f"published {len(rows)} OUI prefixes -> network.oui_vendor")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--publish", action="store_true", help="INSERT the snapshot into ClickHouse")
    ap.add_argument("--json", action="store_true", help="print JSON lines instead of a table")
    ap.add_argument("--publish-oui", nargs="?", const="", metavar="FILE",
                    help="load network.oui_vendor (nmap-mac-prefixes format) and exit")
    args = ap.parse_args()
    if args.publish_oui is not None:
        publish_oui(args.publish_oui or None)
        return 0
    rows = build()
    if args.publish:
        publish(rows)
    elif args.json:
        for r in rows:
            print(json.dumps(r))
    else:
        for r in rows:
            print(f"{r['prefix']:<18} {r['kind']:<16} {r['name']:<28} {r['zone']:<10} "
                  f"{r['vlan'] or '':<4} {r['mac']:<18} {r['source']}")
        print(f"{len(rows)} rows", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
