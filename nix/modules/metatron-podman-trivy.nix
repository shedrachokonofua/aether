# Daily Podman Container Trivy CVE & CycloneDX SBOM Scanner
#
# Runs locally on Podman Quadlet NixOS VMs, enumerates running containers via
# `podman ps --format json`, deduplicates unique image IDs, scans each image
# from local Podman storage via `podman save` + `trivy image --input`, and
# publishes to ClickHouse:
#   - Content-addressed CycloneDX SBOMs -> `metatron.sbom_blobs`
#   - Point-in-time ASOF-JOIN pointers  -> `metatron.sbom_snapshots` (generator = 'trivy')
#   - Container OS/library CVE rows     -> `estate_updates.vulnerabilities` (source = 'trivy')
{ config, lib, pkgs, ... }:

let
  cfg = config.aether.metatron-podman-trivy;
  secretHost =
    if cfg.secretHostName != "" then cfg.secretHostName
    else if (config.aether.openbao-agent.authRole or "") != "" then config.aether.openbao-agent.authRole
    else config.networking.hostName;
  targetHost =
    if cfg.targetName != "" then cfg.targetName
    else config.networking.hostName;

  scanScript = pkgs.writers.writePython3 "metatron-podman-trivy-sync" {
    flakeIgnore = [ "E501" ];
  } ''
    import datetime
    import hashlib
    import json
    import os
    import pathlib
    import subprocess
    import sys
    import tempfile
    import urllib.parse
    import urllib.request

    CLICKHOUSE_URL = os.environ.get(
        "METATRON_CLICKHOUSE_URL",
        "https://clickhouse.home.shdr.ch",
    ).rstrip("/")
    TARGET_HOST = os.environ.get("METATRON_TRIVY_TARGET_HOST", "").strip()
    PW_FILE = pathlib.Path("/run/secrets/metatron-podman-trivy-clickhouse.pw")
    CACHE_DIR = pathlib.Path("/var/cache/metatron-podman-trivy")
    TMP_ROOT = pathlib.Path("/var/lib/metatron-podman-trivy/tmp")


    def ch_insert_ndjson(table, rows, password):
        if not rows:
            return
        payload = "".join(json.dumps(r, separators=(",", ":")) + "\n" for r in rows)
        query = urllib.parse.quote(f"INSERT INTO {table} FORMAT JSONEachRow")
        req = urllib.request.Request(
            f"{CLICKHOUSE_URL}/?query={query}",
            data=payload.encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "X-ClickHouse-User": "metatron",
                "X-ClickHouse-Key": password,
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            resp.read()


    def map_severity(raw):
        sev = (raw or "").strip().lower()
        if sev in ("critical", "high", "medium", "low", "info"):
            return sev
        if sev == "moderate":
            return "medium"
        return "unknown"


    def extract_cvss(vuln):
        cvss = vuln.get("CVSS") or {}
        best = 0.0
        if isinstance(cvss, dict):
            for entry in cvss.values():
                if isinstance(entry, dict):
                    for key in ("V3Score", "V4Score", "V2Score"):
                        val = entry.get(key)
                        if isinstance(val, (int, float)) and float(val) > best:
                            best = float(val)
        return best


    def list_running_containers():
        proc = subprocess.run(
            ["podman", "ps", "--format", "json"],
            capture_output=True,
            text=True,
            check=True,
        )
        raw = proc.stdout.strip()
        if not raw or raw == "null":
            return []
        items = json.loads(raw)
        containers = []
        for c in items:
            if c.get("IsInfra"):
                continue
            names = c.get("Names") or []
            cname = names[0] if isinstance(names, list) and names else str(c.get("Id", ""))[:12]
            cname = cname.lstrip("/")
            if not cname or cname.endswith("-infra"):
                continue
            image_ref = str(c.get("Image") or "").strip()
            image_id = str(c.get("ImageID") or "").strip()
            if not image_id:
                continue
            containers.append((cname, image_id, image_ref))
        return containers


    def scan_image(image_id, image_ref, db_ready):
        TMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="trivy-img-", dir=str(TMP_ROOT)) as tmpdir:
            tar_path = pathlib.Path(tmpdir) / "image.tar"
            vuln_path = pathlib.Path(tmpdir) / "vulns.json"
            cdx_path = pathlib.Path(tmpdir) / "sbom.cdx.json"

            # Save directly from local Podman storage (handles both registry & localhost/* images)
            save_proc = subprocess.run(
                ["podman", "save", "-o", str(tar_path), image_id],
                capture_output=True,
                text=True,
            )
            if save_proc.returncode != 0:
                subprocess.run(
                    ["podman", "save", "--format", "oci-archive", "-o", str(tar_path), image_id],
                    check=True,
                )

            base_cmd = [
                "trivy",
                "image",
                "--quiet",
                "--cache-dir",
                str(CACHE_DIR),
                "--input",
                str(tar_path),
            ]
            vuln_cmd = base_cmd + [
                "--format",
                "json",
                "--scanners",
                "vuln",
                "--output",
                str(vuln_path),
            ]
            if db_ready:
                vuln_cmd.append("--skip-db-update")
            subprocess.run(vuln_cmd, check=True)

            cdx_cmd = base_cmd + [
                "--format",
                "cyclonedx",
                "--skip-db-update",
                "--output",
                str(cdx_path),
            ]
            subprocess.run(cdx_cmd, check=True)

            vuln_doc = json.loads(vuln_path.read_text(encoding="utf-8"))
            cdx_bytes = cdx_path.read_bytes()
            return vuln_doc, cdx_bytes


    def main():
        if not TARGET_HOST:
            print("metatron-podman-trivy: METATRON_TRIVY_TARGET_HOST is empty", file=sys.stderr)
            sys.exit(1)
        password = PW_FILE.read_text(encoding="utf-8").strip()
        if not password:
            print("metatron-podman-trivy: empty ClickHouse password", file=sys.stderr)
            sys.exit(1)

        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        TMP_ROOT.mkdir(parents=True, exist_ok=True)

        containers = list_running_containers()
        if not containers:
            print(f"metatron-podman-trivy: {TARGET_HOST}: no running Podman containers", flush=True)
            return

        # Deduplicate by ImageID so replicated containers scan once
        by_image = {}
        for cname, image_id, image_ref in containers:
            entry = by_image.setdefault(image_id, {"image_ref": image_ref, "containers": []})
            entry["containers"].append(cname)

        now_ch = datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%d %H:%M:%S.%f"
        )[:-3]

        db_ready = False
        scanned = 0
        total_vulns = 0
        total_components = 0
        failures = []

        for image_id, info in sorted(by_image.items()):
            image_ref = info["image_ref"] or image_id[:16]
            cnames = sorted(info["containers"])
            try:
                vuln_doc, cdx_bytes = scan_image(image_id, image_ref, db_ready)
                db_ready = True
                sbom_sha256 = hashlib.sha256(cdx_bytes).hexdigest()
                cdx_doc = json.loads(cdx_bytes.decode("utf-8"))
                spec_ver = str(cdx_doc.get("specVersion") or "1.6")
                sbom_format = f"cyclonedx-{spec_ver}"
                comp_count = len(cdx_doc.get("components") or [])

                ch_insert_ndjson(
                    "metatron.sbom_blobs",
                    [
                        {
                            "sbom_sha256": sbom_sha256,
                            "format": sbom_format,
                            "component_count": comp_count,
                            "sbom_json": cdx_bytes.decode("utf-8"),
                            "seaweedfs_key": "",
                            "stored_at": now_ch,
                        }
                    ],
                    password,
                )

                raw_vulns = []
                seen_v = set()
                for res in vuln_doc.get("Results") or []:
                    for v in res.get("Vulnerabilities") or []:
                        vid = str(v.get("VulnerabilityID") or "").strip()
                        pkg = str(v.get("PkgName") or "").strip()
                        inst = str(v.get("InstalledVersion") or "").strip()
                        if not vid:
                            continue
                        dedup = (vid, pkg, inst)
                        if dedup in seen_v:
                            continue
                        seen_v.add(dedup)
                        fixed = str(v.get("FixedVersion") or "").strip()
                        raw_vulns.append(
                            (
                                vid,
                                pkg,
                                inst,
                                fixed,
                                map_severity(v.get("Severity")),
                                extract_cvss(v),
                            )
                        )

                snap_rows = []
                vuln_rows = []
                build_rev = image_ref if "@" in image_ref else f"{image_ref}@{image_id[:12]}"
                for cname in cnames:
                    subject = f"{TARGET_HOST}/{cname}"
                    snap_rows.append(
                        {
                            "subject_name": subject,
                            "target_name": TARGET_HOST,
                            "observed_at": now_ch,
                            "sbom_sha256": sbom_sha256,
                            "build_rev": build_rev,
                            "generator": "trivy",
                            "package_count": comp_count,
                        }
                    )
                    for vid, pkg, inst, fixed, sev, cvss in raw_vulns:
                        vuln_rows.append(
                            {
                                "subject_name": subject,
                                "target_name": TARGET_HOST,
                                "vuln_id": vid,
                                "package_name": pkg,
                                "installed_version": inst,
                                "fixed_version": fixed,
                                "fixable": 1 if fixed else 0,
                                "severity": sev,
                                "cvss_score": cvss,
                                "source": "trivy",
                                "first_seen_at": now_ch,
                                "observed_at": now_ch,
                            }
                        )

                ch_insert_ndjson("metatron.sbom_snapshots", snap_rows, password)
                ch_insert_ndjson("estate_updates.vulnerabilities", vuln_rows, password)
                scanned += len(cnames)
                total_vulns += len(vuln_rows)
                total_components += comp_count * len(cnames)
                print(
                    f"metatron-podman-trivy: {TARGET_HOST} [{','.join(cnames)}] ok "
                    f"(components={comp_count}, vulns={len(raw_vulns)}, sha256={sbom_sha256[:12]})",
                    flush=True,
                )
            except Exception as exc:
                failures.append((image_ref, str(exc)))
                print(
                    f"metatron-podman-trivy: {TARGET_HOST} image {image_ref} failed: {exc}",
                    file=sys.stderr,
                    flush=True,
                )

        print(
            f"metatron-podman-trivy: {TARGET_HOST} completed {scanned}/{len(containers)} containers "
            f"(components={total_components}, vulns={total_vulns}, failed_images={len(failures)})",
            flush=True,
        )
        if scanned == 0 and failures:
            sys.exit(1)


    if __name__ == "__main__":
        main()
  '';
in
{
  options.aether.metatron-podman-trivy = {
    enable = lib.mkEnableOption "daily Trivy Podman container CVE & CycloneDX SBOM ClickHouse publisher";

    clickhouseUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://clickhouse.home.shdr.ch";
      description = "ClickHouse HTTP endpoint receiving container SBOMs and vulnerability rows.";
    };

    targetName = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Canonical host target_name in ClickHouse (defaults to networking.hostName).";
    };

    secretHostName = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Per-host OpenBao subtree name under kv/data/aether/hosts/<host>/podman-trivy (defaults to openbao-agent authRole or hostName).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d /var/lib/metatron-podman-trivy 0750 root root -"
      "d /var/lib/metatron-podman-trivy/tmp 0750 root root -"
      "d /var/cache/metatron-podman-trivy 0750 root root -"
    ];

    aether.openbao-agent.templates."metatron-podman-trivy-clickhouse.pw" = {
      contents = ''{{ with secret "kv/data/aether/hosts/${secretHost}/podman-trivy" }}{{ .Data.data.clickhouse_password }}{{ end }}'';
      perms = "0400";
      noNewline = true;
    };

    systemd.services.metatron-podman-trivy = {
      description = "Metatron daily Podman container Trivy CVE & CycloneDX SBOM publisher";
      after = [ "network-online.target" "vault-agent.service" ];
      wants = [ "network-online.target" "vault-agent.service" ];
      unitConfig.ConditionPathExists = "/run/secrets/metatron-podman-trivy-clickhouse.pw";
      path = with pkgs; [
        podman
        trivy
        coreutils
      ];
      environment = {
        METATRON_CLICKHOUSE_URL = cfg.clickhouseUrl;
        METATRON_TRIVY_TARGET_HOST = targetHost;
        TRIVY_CACHE_DIR = "/var/cache/metatron-podman-trivy";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${scanScript}";
        Nice = 15;
        IOSchedulingClass = "idle";
        CPUWeight = 20;
        MemoryMax = "2G";
        TimeoutStartSec = "45m";
      };
    };

    systemd.timers.metatron-podman-trivy = {
      description = "Daily Podman container Trivy CVE & SBOM scan";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "03:45";
        RandomizedDelaySec = "15m";
        Persistent = true;
      };
    };
  };
}
