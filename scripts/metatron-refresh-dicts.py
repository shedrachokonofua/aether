#!/usr/bin/env python3
"""Refresh Metatron's 10 free threat/context enrichment dictionaries in ClickHouse.

Populates the backing tables defined in
ansible/playbooks/monitoring_stack/clickhouse/28-metatron-zeek-pqc-enrichment.sql
and triggers `SYSTEM RELOAD DICTIONARY` for each updated dictionary:

  1. ipinfo_asn      - IPinfo Lite (Country + ASN; falls back to free iptoasn.com TSV if no token)
  2. ja4db           - FoxIO JA4DB (known benign vs malware TLS/app fingerprints)
  3. ieee_oui        - IEEE MA-L OUI MAC vendor registry
  4. doh_providers   - dibdot + HaGeZi DoH bypass domains & IPv4s
  5. abusech_ioc     - abuse.ch ThreatFox + URLhaus + Feodo Tracker IOCs
  6. tor_exits       - Tor Project bulk exit node list
  7. spamhaus_drop   - Spamhaus DROP / EDROP CIDRs
  8. firehol         - FireHOL Levels 1-3 malicious IP/CIDR blocklists
  9. tranco_top1m    - Tranco Top 1M domains (false-positive suppressor)
 10. cloud_ip_ranges - AWS, GCP, Cloudflare, OCI, Hetzner, DigitalOcean CIDRs

Uses Python 3 standard library only (zero external pip dependencies).
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import gzip
import io
import ipaddress
import json
import logging
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import Any, Callable, Iterable

LOG = logging.getLogger("metatron-refresh-dicts")

USER_AGENT = "aether-metatron-dict-refresh/1.0 (+https://home.shdr.ch)"
BATCH_SIZE = 25000

URLS = {
    "ipinfo_lite": "https://ipinfo.io/data/ipinfo_lite.json.gz?token={token}",
    "iptoasn_v4": "https://iptoasn.com/data/ip2asn-v4.tsv.gz",
    "ja4db": "https://ja4db.com/api/read/",
    "ieee_oui": "https://standards-oui.ieee.org/oui/oui.csv",
    "dibdot_doh_domains": "https://raw.githubusercontent.com/dibdot/DoH-IP-blocklists/master/doh-domains.txt",
    "dibdot_doh_ipv4": "https://raw.githubusercontent.com/dibdot/DoH-IP-blocklists/master/doh-ipv4.txt",
    "hagezi_doh": "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/doh-onlydomains.txt",
    "feodo_ips": "https://feodotracker.abuse.ch/downloads/ipblocklist.csv",
    "sslbl_ips": "https://sslbl.abuse.ch/blacklist/sslipblacklist.txt",
    "et_compromised_ips": "https://rules.emergingthreats.net/blockrules/compromised-ips.txt",
    "cins_badguys": "https://cinsscore.com/list/ci-badguys.txt",
    "cisa_kev": "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json",
    "first_epss_gz": "https://epss.empiricalsecurity.com/epss_scores-current.csv.gz",
    "tor_exits": "https://check.torproject.org/torbulkexitlist",
    "spamhaus_drop": "https://www.spamhaus.org/drop/drop.txt",
    "spamhaus_edrop": "https://www.spamhaus.org/drop/edrop.txt",
    "firehol_l1": "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level1.netset",
    "firehol_l2": "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level2.netset",
    "firehol_l3": "https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/firehol_level3.netset",
    "tranco_zip": "https://tranco-list.eu/top-1m.csv.zip",
    "cloud_aws": "https://ip-ranges.amazonaws.com/ip-ranges.json",
    "cloud_gcp": "https://www.gstatic.com/ipranges/cloud.json",
    "cloud_cf_v4": "https://www.cloudflare.com/ips-v4",
    "cloud_oci": "https://docs.oracle.com/en-us/iaas/tools/public_ip_ranges.json",
    "cloud_do": "https://digitalocean.com/geo/google.csv",
    "cloud_hetzner_as24940": "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS24940",
    "cloud_hetzner_as213230": "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS213230",
}

DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$")


def now_ch() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")


def fetch_bytes(url: str, timeout: int = 60) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def normalize_ipv4_cidr(raw: str) -> str | None:
    s = raw.strip()
    if not s:
        return None
    try:
        net = ipaddress.ip_network(s, strict=False)
    except ValueError:
        return None
    if net.version != 4:
        return None
    return str(net)


def normalize_ipv4(raw: str) -> str | None:
    s = raw.strip()
    try:
        addr = ipaddress.ip_address(s)
    except ValueError:
        return None
    return str(addr) if addr.version == 4 else None


def clean_domain(raw: str) -> str | None:
    s = raw.strip().lower().rstrip(".")
    if not s or s.startswith("#") or s.startswith("!"):
        return None
    # Strip AdGuard / hosts prefixes if present
    if s.startswith("||") and s.endswith("^"):
        s = s[2:-1]
    elif " " in s or "\t" in s:
        parts = s.split()
        s = parts[-1]
    if DOMAIN_RE.match(s):
        return s
    return None


def iter_range_cidrs(start_ip: str, end_ip: str) -> Iterable[str]:
    try:
        start = ipaddress.IPv4Address(start_ip)
        end = ipaddress.IPv4Address(end_ip)
        if int(start) > int(end):
            return []
        return (str(net) for net in ipaddress.summarize_address_range(start, end))
    except ValueError:
        return []


# ---------------------------------------------------------------------------
# Per-dictionary fetch & normalize functions
# ---------------------------------------------------------------------------

def load_ipinfo_asn(loaded_at: str, timeout: int, ipinfo_token: str | None) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}
    if ipinfo_token:
        url = URLS["ipinfo_lite"].format(token=urllib.parse.quote(ipinfo_token, safe=""))
        LOG.info("Fetching IPinfo Lite database")
        raw = gzip.decompress(fetch_bytes(url, timeout=max(timeout, 120)))
        for line in raw.splitlines():
            if not line:
                continue
            rec = json.loads(line)
            prefix = normalize_ipv4_cidr(rec.get("network", ""))
            if not prefix:
                continue
            rows[prefix] = {
                "prefix": prefix,
                "country_code": str(rec.get("country_code") or "")[:8],
                "country_name": str(rec.get("country") or ""),
                "continent_code": str(rec.get("continent_code") or "")[:8],
                "asn": str(rec.get("asn") or ""),
                "as_name": str(rec.get("as_name") or ""),
                "as_domain": str(rec.get("as_domain") or ""),
                "loaded_at": loaded_at,
            }
        return list(rows.values())

    LOG.info("No IPinfo token provided; using free iptoasn.com v4 TSV fallback")
    raw = gzip.decompress(fetch_bytes(URLS["iptoasn_v4"], timeout=max(timeout, 120))).decode("utf-8", errors="replace")
    for line in raw.splitlines():
        parts = line.split("\t")
        if len(parts) < 5:
            continue
        start_ip, end_ip, asn_num, country, as_desc = parts[:5]
        if asn_num == "0":
            continue
        asn_str = f"AS{asn_num}"
        for cidr in iter_range_cidrs(start_ip, end_ip):
            rows[cidr] = {
                "prefix": cidr,
                "country_code": country.strip() if country.strip() != "None" else "",
                "country_name": "",
                "continent_code": "",
                "asn": asn_str,
                "as_name": as_desc.strip(),
                "as_domain": "",
                "loaded_at": loaded_at,
            }
    return list(rows.values())


def load_ja4db(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    data = json.loads(fetch_bytes(URLS["ja4db"], timeout=timeout).decode("utf-8", errors="replace"))
    rows: dict[str, dict[str, Any]] = {}
    if not isinstance(data, list):
        return []
    for entry in data:
        if not isinstance(entry, dict):
            continue
        fp = (
            entry.get("ja4_fingerprint")
            or entry.get("ja4s_fingerprint")
            or entry.get("ja4h_fingerprint")
            or entry.get("ja4x_fingerprint")
            or entry.get("ja4t_fingerprint")
            or ""
        ).strip()
        if not fp:
            continue
        notes = str(entry.get("notes") or "")
        app = str(entry.get("application") or "")
        cat = "malware" if any(k in (notes + " " + app).lower() for k in ("malware", "c2", "botnet", "cobalt", "sliver", "metasploit", "rat")) else "benign"
        rows[fp] = {
            "ja4": fp,
            "application": app,
            "library": str(entry.get("library") or ""),
            "device": str(entry.get("device") or ""),
            "os": str(entry.get("os") or ""),
            "category": cat,
            "verified": 1 if entry.get("verified") else 0,
            "notes": notes[:512],
            "loaded_at": loaded_at,
        }
    return list(rows.values())


def load_ieee_oui(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    text = fetch_bytes(URLS["ieee_oui"], timeout=timeout).decode("utf-8", errors="replace")
    reader = csv.DictReader(io.StringIO(text))
    rows: dict[str, dict[str, Any]] = {}
    for rec in reader:
        assignment = (rec.get("Assignment") or "").strip().lower()
        org = (rec.get("Organization Name") or "").strip()
        if len(assignment) == 6 and all(c in "0123456789abcdef" for c in assignment) and org:
            rows[assignment] = {
                "oui": assignment,
                "vendor": org,
                "loaded_at": loaded_at,
            }
    return list(rows.values())


def load_doh_providers(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}
    for key, ind_type, src in (
        ("dibdot_doh_domains", "domain", "dibdot"),
        ("dibdot_doh_ipv4", "ipv4", "dibdot"),
        ("hagezi_doh", "domain", "hagezi"),
    ):
        try:
            text = fetch_bytes(URLS[key], timeout=timeout).decode("utf-8", errors="replace")
        except Exception as exc:
            LOG.warning("Failed fetching DoH feed %s: %s", key, exc)
            continue
        for raw_line in text.splitlines():
            line = raw_line.split("#", 1)[0].strip()
            if not line:
                continue
            val = normalize_ipv4(line) if ind_type == "ipv4" else clean_domain(line)
            if not val:
                continue
            rows[val] = {
                "indicator": val,
                "indicator_type": ind_type,
                "source": src,
                "loaded_at": loaded_at,
            }
    return list(rows.values())


def load_abusech_ioc(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}

    # 1. abuse.ch Feodo Tracker C2 IP blocklist (CSV)
    try:
        feodo_text = fetch_bytes(URLS["feodo_ips"], timeout=timeout).decode("utf-8", errors="replace")
        lines = [ln for ln in feodo_text.splitlines() if ln and not ln.startswith("#")]
        for rec in csv.reader(lines):
            if len(rec) >= 2:
                ip = normalize_ipv4(rec[1])
                malware = rec[5].strip() if len(rec) > 5 and rec[5].strip() else "feodo_botnet_c2"
                if ip:
                    rows[ip] = {
                        "indicator": ip,
                        "indicator_type": "ipv4",
                        "feed": "feodo",
                        "malware_family": malware[:128],
                        "threat_type": "botnet_cc",
                        "confidence": 95,
                        "loaded_at": loaded_at,
                    }
    except Exception as exc:
        LOG.warning("Feodo fetch failed: %s", exc)

    # 2. abuse.ch SSLBL malicious C2 IP list
    try:
        sslbl_text = fetch_bytes(URLS["sslbl_ips"], timeout=timeout).decode("utf-8", errors="replace")
        for line in sslbl_text.splitlines():
            ip = normalize_ipv4(line.split("#", 1)[0])
            if ip:
                rows.setdefault(
                    ip,
                    {
                        "indicator": ip,
                        "indicator_type": "ipv4",
                        "feed": "sslbl",
                        "malware_family": "malicious_ssl_c2",
                        "threat_type": "botnet_cc",
                        "confidence": 90,
                        "loaded_at": loaded_at,
                    },
                )
    except Exception as exc:
        LOG.warning("SSLBL fetch failed: %s", exc)

    # 3. Emerging Threats Compromised IPs
    try:
        et_text = fetch_bytes(URLS["et_compromised_ips"], timeout=timeout).decode("utf-8", errors="replace")
        for line in et_text.splitlines():
            ip = normalize_ipv4(line.split("#", 1)[0])
            if ip:
                rows.setdefault(
                    ip,
                    {
                        "indicator": ip,
                        "indicator_type": "ipv4",
                        "feed": "et_compromised",
                        "malware_family": "compromised_host",
                        "threat_type": "malicious_ip",
                        "confidence": 85,
                        "loaded_at": loaded_at,
                    },
                )
    except Exception as exc:
        LOG.warning("Emerging Threats compromised IPs fetch failed: %s", exc)

    # 4. CINS Army active malicious IPs
    try:
        cins_text = fetch_bytes(URLS["cins_badguys"], timeout=timeout).decode("utf-8", errors="replace")
        for line in cins_text.splitlines():
            ip = normalize_ipv4(line.split("#", 1)[0])
            if ip:
                rows.setdefault(
                    ip,
                    {
                        "indicator": ip,
                        "indicator_type": "ipv4",
                        "feed": "cins_army",
                        "malware_family": "cins_attacker",
                        "threat_type": "malicious_ip",
                        "confidence": 80,
                        "loaded_at": loaded_at,
                    },
                )
    except Exception as exc:
        LOG.warning("CINS Army fetch failed: %s", exc)

    return list(rows.values())


def load_kev_epss(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}

    # 1. CISA Known Exploited Vulnerabilities (authoritative catalog)
    try:
        kev_doc = json.loads(fetch_bytes(URLS["cisa_kev"], timeout=timeout).decode("utf-8", errors="replace"))
        for v in kev_doc.get("vulnerabilities", []):
            cve = str(v.get("cveID") or "").strip().upper()
            if not cve.startswith("CVE-"):
                continue
            rows[cve] = {
                "cve_id": cve,
                "in_cisa_kev": 1,
                "date_added": str(v.get("dateAdded") or "1970-01-01")[:10],
                "due_date": str(v.get("dueDate") or "1970-01-01")[:10],
                "ransomware_use": str(v.get("knownRansomwareCampaignUse") or "Unknown")[:32],
                "vendor_project": str(v.get("vendorProject") or "")[:128],
                "product": str(v.get("product") or "")[:128],
                "epss_v4": 0.0,
                "epss_percentile": 0.0,
                "loaded_at": loaded_at,
            }
    except Exception as exc:
        LOG.warning("CISA KEV fetch failed: %s", exc)

    # 2. FIRST.org EPSS v4 daily scores (full gzip CSV; keep all KEV CVEs + all CVEs >= 0.005)
    try:
        raw_gz = fetch_bytes(URLS["first_epss_gz"], timeout=max(timeout, 90))
        with gzip.GzipFile(fileobj=io.BytesIO(raw_gz)) as gz:
            for raw_line in io.TextIOWrapper(gz, encoding="utf-8", errors="replace"):
                if not raw_line or raw_line.startswith("#") or raw_line.startswith("cve,"):
                    continue
                parts = raw_line.strip().split(",")
                if len(parts) < 3:
                    continue
                cve = parts[0].strip().upper()
                if not cve.startswith("CVE-"):
                    continue
                try:
                    epss = float(parts[1])
                    pct = float(parts[2])
                except ValueError:
                    continue
                if cve in rows:
                    rows[cve]["epss_v4"] = round(epss, 5)
                    rows[cve]["epss_percentile"] = round(pct, 5)
                elif epss >= 0.005:
                    rows[cve] = {
                        "cve_id": cve,
                        "in_cisa_kev": 0,
                        "date_added": "1970-01-01",
                        "due_date": "1970-01-01",
                        "ransomware_use": "",
                        "vendor_project": "",
                        "product": "",
                        "epss_v4": round(epss, 5),
                        "epss_percentile": round(pct, 5),
                        "loaded_at": loaded_at,
                    }
    except Exception as exc:
        LOG.warning("FIRST.org EPSS v4 fetch failed: %s", exc)

    return list(rows.values())


def load_tor_exits(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    text = fetch_bytes(URLS["tor_exits"], timeout=timeout).decode("utf-8", errors="replace")
    rows: dict[str, dict[str, Any]] = {}
    for line in text.splitlines():
        ip = normalize_ipv4(line.split("#", 1)[0])
        if ip:
            rows[ip] = {"ip": ip, "is_tor_exit": 1, "loaded_at": loaded_at}
    return list(rows.values())


def load_spamhaus_drop(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}
    for key, list_name in (("spamhaus_drop", "drop"), ("spamhaus_edrop", "edrop")):
        try:
            text = fetch_bytes(URLS[key], timeout=timeout).decode("utf-8", errors="replace")
        except Exception as exc:
            LOG.warning("Spamhaus %s fetch failed: %s", list_name, exc)
            continue
        for line in text.splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith(";"):
                continue
            parts = stripped.split(";")
            cidr = normalize_ipv4_cidr(parts[0])
            if not cidr:
                continue
            sbl = parts[1].strip() if len(parts) > 1 else ""
            rows[cidr] = {
                "prefix": cidr,
                "sbl_ref": sbl,
                "list_name": list_name,
                "loaded_at": loaded_at,
            }
    return list(rows.values())


def load_firehol(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    # Deduplicate keeping the strictest (lowest) FireHOL level per CIDR.
    rows: dict[str, dict[str, Any]] = {}
    for key, lvl, name in (
        ("firehol_l1", 1, "firehol_level1"),
        ("firehol_l2", 2, "firehol_level2"),
        ("firehol_l3", 3, "firehol_level3"),
    ):
        try:
            text = fetch_bytes(URLS[key], timeout=timeout).decode("utf-8", errors="replace")
        except Exception as exc:
            LOG.warning("FireHOL %s fetch failed: %s", name, exc)
            continue
        for line in text.splitlines():
            raw = line.split("#", 1)[0].strip()
            cidr = normalize_ipv4_cidr(raw)
            if not cidr:
                continue
            # Never populate RFC1918/private/loopback into external threat lists
            net = ipaddress.IPv4Network(cidr)
            if net.is_private or net.is_loopback or net.is_link_local or net.is_multicast:
                continue
            if cidr not in rows or lvl < rows[cidr]["level"]:
                rows[cidr] = {
                    "prefix": cidr,
                    "level": lvl,
                    "list_name": name,
                    "loaded_at": loaded_at,
                }
    return list(rows.values())


def load_tranco_top1m(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    raw = fetch_bytes(URLS["tranco_zip"], timeout=max(timeout, 120))
    rows: dict[str, dict[str, Any]] = {}
    with zipfile.ZipFile(io.BytesIO(raw)) as zf:
        csv_name = zf.namelist()[0]
        with zf.open(csv_name) as fh:
            for raw_line in io.TextIOWrapper(fh, encoding="utf-8", errors="replace"):
                parts = raw_line.strip().split(",", 1)
                if len(parts) != 2:
                    continue
                try:
                    rank = int(parts[0])
                except ValueError:
                    continue
                dom = clean_domain(parts[1])
                if dom:
                    rows[dom] = {"domain": dom, "rank": rank, "loaded_at": loaded_at}
    return list(rows.values())


def load_cloud_ip_ranges(loaded_at: str, timeout: int, **_: Any) -> list[dict[str, Any]]:
    rows: dict[str, dict[str, Any]] = {}

    def add(cidr_raw: str, provider: str, region: str = "", service: str = "") -> None:
        cidr = normalize_ipv4_cidr(cidr_raw)
        if cidr:
            rows[cidr] = {
                "prefix": cidr,
                "provider": provider,
                "region": region[:64],
                "service": service[:64],
                "loaded_at": loaded_at,
            }

    # AWS
    try:
        aws = json.loads(fetch_bytes(URLS["cloud_aws"], timeout=timeout))
        for item in aws.get("prefixes", []):
            add(item.get("ip_prefix", ""), "aws", item.get("region", ""), item.get("service", ""))
    except Exception as exc:
        LOG.warning("AWS IP ranges fetch failed: %s", exc)

    # GCP
    try:
        gcp = json.loads(fetch_bytes(URLS["cloud_gcp"], timeout=timeout))
        for item in gcp.get("prefixes", []):
            if "ipv4Prefix" in item:
                add(item["ipv4Prefix"], "gcp", item.get("scope", ""), item.get("service", "Google Cloud"))
    except Exception as exc:
        LOG.warning("GCP IP ranges fetch failed: %s", exc)

    # Cloudflare
    try:
        cf_text = fetch_bytes(URLS["cloud_cf_v4"], timeout=timeout).decode("utf-8", errors="replace")
        for line in cf_text.splitlines():
            add(line, "cloudflare", "global", "edge")
    except Exception as exc:
        LOG.warning("Cloudflare IP ranges fetch failed: %s", exc)

    # OCI
    try:
        oci = json.loads(fetch_bytes(URLS["cloud_oci"], timeout=timeout))
        for region_obj in oci.get("regions", []):
            region = region_obj.get("region", "")
            for c in region_obj.get("cidrs", []):
                tags = ",".join(c.get("tags", []))
                add(c.get("cidr", ""), "oci", region, tags)
    except Exception as exc:
        LOG.warning("OCI IP ranges fetch failed: %s", exc)

    # DigitalOcean
    try:
        do_text = fetch_bytes(URLS["cloud_do"], timeout=timeout).decode("utf-8", errors="replace")
        for rec in csv.reader(io.StringIO(do_text)):
            if len(rec) >= 3:
                add(rec[0], "digitalocean", rec[1], rec[2])
    except Exception as exc:
        LOG.warning("DigitalOcean IP ranges fetch failed: %s", exc)

    # Hetzner (RIPE Stat announced prefixes for AS24940 & AS213230)
    for key, asn in (("cloud_hetzner_as24940", "AS24940"), ("cloud_hetzner_as213230", "AS213230")):
        try:
            hz = json.loads(fetch_bytes(URLS[key], timeout=timeout))
            for item in hz.get("data", {}).get("prefixes", []):
                add(item.get("prefix", ""), "hetzner", "eu", asn)
        except Exception as exc:
            LOG.warning("Hetzner %s fetch failed: %s", asn, exc)

    return list(rows.values())


SOURCES: dict[str, tuple[str, str, Callable[..., list[dict[str, Any]]]]] = {
    "ipinfo_asn": ("metatron.dict_ipinfo_asn", "metatron.ipinfo_asn_dict", load_ipinfo_asn),
    "ja4db": ("metatron.dict_ja4db", "metatron.ja4db_dict", load_ja4db),
    "ieee_oui": ("metatron.dict_ieee_oui", "metatron.ieee_oui_dict", load_ieee_oui),
    "doh_providers": ("metatron.dict_doh_providers", "metatron.doh_providers_dict", load_doh_providers),
    "abusech_ioc": ("metatron.dict_abusech_ioc", "metatron.abusech_ioc_dict", load_abusech_ioc),
    "tor_exits": ("metatron.dict_tor_exits", "metatron.tor_exits_dict", load_tor_exits),
    "spamhaus_drop": ("metatron.dict_spamhaus_drop", "metatron.spamhaus_drop_dict", load_spamhaus_drop),
    "firehol": ("metatron.dict_firehol", "metatron.firehol_dict", load_firehol),
    "tranco_top1m": ("metatron.dict_tranco_top1m", "metatron.tranco_top1m_dict", load_tranco_top1m),
    "cloud_ip_ranges": ("metatron.dict_cloud_ip_ranges", "metatron.cloud_ip_ranges_dict", load_cloud_ip_ranges),
    "kev_epss": ("metatron.dict_kev_epss", "metatron.kev_epss_dict", load_kev_epss),
}


# ---------------------------------------------------------------------------
# ClickHouse HTTP client (stdlib only)
# ---------------------------------------------------------------------------

class ClickHouseClient:
    def __init__(self, base_url: str, user: str, password: str, timeout: int = 60) -> None:
        self.base_url = base_url.rstrip("/")
        self.user = user
        self.password = password
        self.timeout = timeout

    def _headers(self) -> dict[str, str]:
        headers = {"User-Agent": USER_AGENT, "X-ClickHouse-User": self.user}
        if self.password:
            headers["X-ClickHouse-Key"] = self.password
        return headers

    def execute(self, query: str, body: bytes | None = None) -> str:
        qs = urllib.parse.urlencode({"query": query})
        url = f"{self.base_url}/?{qs}"
        req = urllib.request.Request(url, data=body, headers=self._headers(), method="POST")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"ClickHouse HTTP {exc.code} for query `{query[:80]}`: {err_body}") from exc

    def insert_json_each_row(self, table: str, rows: list[dict[str, Any]]) -> int:
        if not rows:
            return 0
        total = 0
        for idx in range(0, len(rows), BATCH_SIZE):
            batch = rows[idx : idx + BATCH_SIZE]
            payload = "\n".join(json.dumps(r, separators=(",", ":")) for r in batch).encode("utf-8") + b"\n"
            self.execute(f"INSERT INTO {table} FORMAT JSONEachRow", body=payload)
            total += len(batch)
        return total


def read_secret(path: str | None, env_var: str) -> str:
    if path and Path(path).is_file():
        return Path(path).read_text(encoding="utf-8").strip()
    return os.environ.get(env_var, "").strip()


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Refresh Metatron's 10 free ClickHouse enrichment dictionaries.")
    p.add_argument(
        "--sources",
        default="all",
        help=f"Comma-separated subset of sources or 'all'. Valid: {','.join(SOURCES)}",
    )
    p.add_argument("--clickhouse-url", default=os.environ.get("CLICKHOUSE_URL", "http://127.0.0.1:8123"))
    p.add_argument("--clickhouse-user", default=os.environ.get("CLICKHOUSE_USER", "aether"))
    p.add_argument("--clickhouse-password-file", default=os.environ.get("CLICKHOUSE_PASSWORD_FILE"))
    p.add_argument("--ipinfo-token-file", default=os.environ.get("IPINFO_TOKEN_FILE"))
    p.add_argument("--timeout", type=int, default=60, help="Per-feed HTTP timeout in seconds")
    p.add_argument("--dry-run", action="store_true", help="Fetch and normalize feeds without writing to ClickHouse")
    p.add_argument("--no-reload", action="store_true", help="Skip SYSTEM RELOAD DICTIONARY after insert")
    p.add_argument("--strict", action="store_true", help="Exit non-zero if ANY source fails")
    p.add_argument("--verbose", action="store_true")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    if args.sources == "all":
        selected = list(SOURCES.keys())
    else:
        selected = [s.strip() for s in args.sources.split(",") if s.strip()]
        unknown = [s for s in selected if s not in SOURCES]
        if unknown:
            LOG.error("Unknown source(s): %s. Valid: %s", ", ".join(unknown), ", ".join(SOURCES))
            return 2

    ch_password = read_secret(args.clickhouse_password_file, "CLICKHOUSE_PASSWORD")
    ipinfo_token = read_secret(args.ipinfo_token_file, "IPINFO_TOKEN") or None
    client = ClickHouseClient(args.clickhouse_url, args.clickhouse_user, ch_password, timeout=max(args.timeout, 120))
    loaded_at = now_ch()

    summary: dict[str, dict[str, Any]] = {}
    failures = 0

    for name in selected:
        table, dictionary, loader = SOURCES[name]
        try:
            LOG.info("[%s] Fetching & normalizing...", name)
            rows = loader(loaded_at=loaded_at, timeout=args.timeout, ipinfo_token=ipinfo_token)
            if not rows:
                raise RuntimeError("0 normalized rows returned")
            if args.dry_run:
                LOG.info("[%s] DRY-RUN: %d normalized rows ready for %s", name, len(rows), table)
            else:
                # Truncate + reload avoids stale entries lingering forever in ReplacingMergeTree
                # while keeping the dictionary serving its in-memory snapshot until RELOAD.
                client.execute(f"TRUNCATE TABLE IF EXISTS {table}")
                inserted = client.insert_json_each_row(table, rows)
                if not args.no_reload:
                    client.execute(f"SYSTEM RELOAD DICTIONARY {dictionary}")
                LOG.info("[%s] Loaded %d rows into %s and reloaded %s", name, inserted, table, dictionary)
            summary[name] = {"status": "ok", "rows": len(rows), "table": table, "dictionary": dictionary}
        except Exception as exc:
            failures += 1
            LOG.error("[%s] FAILED: %s", name, exc)
            summary[name] = {"status": "error", "error": str(exc), "table": table, "dictionary": dictionary}

    print(json.dumps({"loaded_at": loaded_at, "dry_run": args.dry_run, "results": summary}, indent=2))
    if failures and (args.strict or failures == len(selected)):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
