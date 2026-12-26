# Daily NixOS CycloneDX SBOM & Vulnerability Scanner (tiiuae/sbomnix + vulnxscan)
#
# Runs on nix-builder (where NixOS closures are already built and cached),
# evaluates every x86_64-linux nixosConfiguration in so/aether with
# `sbomnix --impure` + `vulnxscan --impure`, and publishes:
#   - Content-addressed CycloneDX SBOMs -> ClickHouse `metatron.sbom_blobs`
#   - Point-in-time ASOF-JOIN pointers  -> ClickHouse `metatron.sbom_snapshots`
#   - Patch-filtered NixOS CVE rows     -> ClickHouse `estate_updates.vulnerabilities`
{ config, lib, pkgs, facts, ... }:

let
  cfg = config.aether.metatron-sbomnix;

  syncScript = pkgs.writers.writePython3 "metatron-sbomnix-sync" {
    flakeIgnore = [ "E501" ];
  } ''
    import csv
    import datetime
    import hashlib
    import json
    import os
    import pathlib
    import shutil
    import subprocess
    import sys
    import tempfile
    import urllib.parse
    import urllib.request

    REPO_URL = os.environ.get(
        "METATRON_SBOMNIX_REPO_URL",
        "https://gitlab.home.shdr.ch/so/aether.git",
    )
    STATE_DIR = pathlib.Path("/var/lib/metatron-sbomnix")
    REPO_DIR = STATE_DIR / "repo"
    CLICKHOUSE_URL = os.environ.get(
        "METATRON_CLICKHOUSE_URL",
        "https://clickhouse.home.shdr.ch",
    ).rstrip("/")
    PW_FILE = pathlib.Path("/run/secrets/metatron-sbomnix-clickhouse.pw")
    LAST_USE_MARKER = pathlib.Path("/var/lib/nix-builder/last-use")
    BUILDTIME_ONLY = os.environ.get("METATRON_SBOMNIX_BUILDTIME", "0") == "1"


    def touch_last_use():
        try:
            LAST_USE_MARKER.parent.mkdir(parents=True, exist_ok=True)
            LAST_USE_MARKER.touch()
        except OSError:
            pass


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


    LOCAL_FALLBACK_DIR = pathlib.Path(
        os.environ.get("METATRON_SBOMNIX_LOCAL_DIR", "/root/aether-build")
    )


    def sync_repo():
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        try:
            if (REPO_DIR / ".git").is_dir():
                subprocess.run(
                    ["git", "-C", str(REPO_DIR), "fetch", "--depth=1", "origin", "main"],
                    check=True,
                )
                subprocess.run(
                    ["git", "-C", str(REPO_DIR), "reset", "--hard", "origin/main"],
                    check=True,
                )
                return REPO_DIR
            if REPO_DIR.exists():
                shutil.rmtree(REPO_DIR)
            subprocess.run(
                [
                    "git",
                    "clone",
                    "--depth=1",
                    "--branch",
                    "main",
                    REPO_URL,
                    str(REPO_DIR),
                ],
                check=True,
            )
            return REPO_DIR
        except Exception as exc:
            if (LOCAL_FALLBACK_DIR / "flake.nix").is_file():
                print(
                    f"metatron-sbomnix: git sync unavailable ({exc}); using {LOCAL_FALLBACK_DIR}",
                    flush=True,
                )
                return LOCAL_FALLBACK_DIR
            raise


    def get_build_rev(repo_dir):
        lock_path = repo_dir / "flake.lock"
        if lock_path.is_file():
            try:
                lock = json.loads(lock_path.read_text(encoding="utf-8"))
                rev = lock.get("nodes", {}).get("nixos", {}).get("locked", {}).get("rev")
                if rev:
                    return str(rev)
            except Exception:
                pass
        if (repo_dir / ".git").is_dir():
            proc = subprocess.run(
                ["git", "-C", str(repo_dir), "rev-parse", "HEAD"],
                capture_output=True,
                text=True,
                check=True,
            )
            return proc.stdout.strip()
        return "local-aether-build"


    def discover_x86_hosts(repo_dir, env):
        configured = os.environ.get("METATRON_SBOMNIX_TARGETS", "").strip()
        if configured:
            return [h.strip() for h in configured.split(",") if h.strip()]
        expr = "".join([
            "let f = builtins.getFlake (toString ",
            json.dumps(str(repo_dir)),
            "); in builtins.filter ",
            '(n: (f.nixosConfigurations.''${n}.pkgs.stdenv.hostPlatform.system or "") == "x86_64-linux") ',
            "(builtins.attrNames f.nixosConfigurations)",
        ])
        proc = subprocess.run(
            ["nix", "eval", "--impure", "--json", "--expr", expr],
            capture_output=True,
            text=True,
            env=env,
            check=True,
        )
        hosts = json.loads(proc.stdout)
        return sorted(str(h) for h in hosts)


    def parse_severity(raw_val):
        text = (raw_val or "").strip().lower()
        if not text:
            return "unknown", 0.0
        try:
            score = float(text)
            if score >= 9.0:
                return "critical", score
            if score >= 7.0:
                return "high", score
            if score >= 4.0:
                return "medium", score
            if score > 0.0:
                return "low", score
            return "info", 0.0
        except ValueError:
            pass
        if text in ("critical", "high", "medium", "low", "info"):
            return text, 0.0
        if text == "moderate":
            return "medium", 0.0
        return "unknown", 0.0


    def parse_vulns_csv(csv_path, host, now_ch):
        rows = []
        if not csv_path.is_file():
            return rows
        subject_name = f"{host}/nixos-generation"
        seen = set()
        with csv_path.open("r", encoding="utf-8", newline="") as fh:
            reader = csv.DictReader(fh)
            for rec in reader:
                wl = (rec.get("whitelist") or "").strip().lower()
                if wl in ("true", "1", "yes"):
                    continue
                vuln_id = (rec.get("vuln_id") or "").strip()
                if not vuln_id:
                    continue
                pkg = (rec.get("package") or "").strip()
                ver = (rec.get("version") or rec.get("version_local") or "").strip()
                dedup_key = (vuln_id, pkg, ver)
                if dedup_key in seen:
                    continue
                seen.add(dedup_key)
                sev_enum, cvss = parse_severity(rec.get("severity"))
                fixed_ver = (rec.get("fixed_version") or rec.get("fix_versions") or "").strip()
                rows.append(
                    {
                        "subject_name": subject_name,
                        "target_name": host,
                        "vuln_id": vuln_id,
                        "package_name": pkg,
                        "installed_version": ver,
                        "fixed_version": fixed_ver,
                        "fixable": 1 if fixed_ver else 0,
                        "severity": sev_enum,
                        "cvss_score": cvss,
                        "source": "sbomnix",
                        "first_seen_at": now_ch,
                        "observed_at": now_ch,
                    }
                )
        return rows


    def scan_host(repo_dir, host, build_rev, env, password):
        touch_last_use()
        flakeref = f"{repo_dir}#nixosConfigurations.{host}.config.system.build.toplevel"
        now_ch = datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%d %H:%M:%S.%f"
        )[:-3]

        with tempfile.TemporaryDirectory(prefix=f"sbomnix-{host}-") as tmpdir:
            tmp = pathlib.Path(tmpdir)
            cdx_path = tmp / f"{host}.cdx.json"
            csv_path = tmp / f"{host}.sbom.csv"
            spdx_path = tmp / f"{host}.spdx.json"
            vulns_csv_path = tmp / f"{host}.vulns.csv"

            sbom_cmd = [
                "sbomnix",
                "--impure",
                f"--cdx={cdx_path}",
                f"--csv={csv_path}",
                f"--spdx={spdx_path}",
            ]
            if BUILDTIME_ONLY:
                sbom_cmd.append("--buildtime")
            sbom_cmd.append(flakeref)
            subprocess.run(sbom_cmd, env=env, check=True)

            cdx_bytes = cdx_path.read_bytes()
            sbom_sha256 = hashlib.sha256(cdx_bytes).hexdigest()
            cdx_doc = json.loads(cdx_bytes.decode("utf-8"))
            spec_ver = str(cdx_doc.get("specVersion") or "1.6")
            sbom_format = f"cyclonedx-{spec_ver}"
            components = cdx_doc.get("components") or []
            comp_count = len(components)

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
            ch_insert_ndjson(
                "metatron.sbom_snapshots",
                [
                    {
                        "subject_name": f"{host}/nixos-generation",
                        "target_name": host,
                        "observed_at": now_ch,
                        "sbom_sha256": sbom_sha256,
                        "build_rev": build_rev,
                        "generator": "sbomnix",
                        "package_count": comp_count,
                    }
                ],
                password,
            )

            touch_last_use()
            vuln_cmd = [
                "vulnxscan",
                "--impure",
                f"--out={vulns_csv_path}",
            ]
            if BUILDTIME_ONLY:
                vuln_cmd.append("--buildtime")
            vuln_cmd.append(flakeref)
            subprocess.run(vuln_cmd, env=env, check=True)

            vuln_rows = parse_vulns_csv(vulns_csv_path, host, now_ch)
            ch_insert_ndjson("estate_updates.vulnerabilities", vuln_rows, password)
            print(
                f"metatron-sbomnix: {host} ok (components={comp_count}, vulns={len(vuln_rows)}, sha256={sbom_sha256[:12]})",
                flush=True,
            )


    def main():
        touch_last_use()
        password = PW_FILE.read_text(encoding="utf-8").strip()
        if not password:
            print("metatron-sbomnix: empty ClickHouse password", file=sys.stderr)
            sys.exit(1)

        repo_dir = sync_repo()
        build_rev = get_build_rev(repo_dir)

        env = os.environ.copy()
        env.setdefault("XDG_CACHE_HOME", "/var/cache/metatron-sbomnix")

        hosts = discover_x86_hosts(repo_dir, env)
        if not hosts:
            print("metatron-sbomnix: no NixOS targets discovered", file=sys.stderr)
            sys.exit(1)

        succeeded = 0
        failed = []
        for host in hosts:
            try:
                scan_host(repo_dir, host, build_rev, env, password)
                succeeded += 1
            except Exception as exc:
                failed.append((host, str(exc)))
                print(
                    f"metatron-sbomnix: {host} failed: {exc}",
                    file=sys.stderr,
                    flush=True,
                )

        print(
            f"metatron-sbomnix: completed {succeeded}/{len(hosts)} targets (failed={len(failed)})",
            flush=True,
        )
        if succeeded == 0:
            sys.exit(1)


    if __name__ == "__main__":
        main()
  '';
in
{
  options.aether.metatron-sbomnix = {
    enable = lib.mkEnableOption "daily sbomnix + vulnxscan NixOS SBOM/CVE ClickHouse publisher";

    repoUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://gitlab.home.shdr.ch/so/aether.git";
      description = "Git URL of the aether flake repository scanned by sbomnix/vulnxscan.";
    };

    clickhouseUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://clickhouse.home.shdr.ch";
      description = "ClickHouse HTTP endpoint receiving SBOM snapshots and vulnerability rows.";
    };

    targets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Optional explicit NixOS configuration names; empty auto-discovers all x86_64-linux nixosConfigurations.";
    };

    buildtimeOnly = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "If true, pass --buildtime to sbomnix/vulnxscan (skips realising unbuilt derivations).";
    };

    secretPath = lib.mkOption {
      type = lib.types.str;
      default = "kv/data/aether/hosts/nix-builder/sbomnix";
      description = "OpenBao KV v2 data path holding clickhouse_password for metatron-sbomnix.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d /var/lib/metatron-sbomnix 0750 root root -"
      "d /var/cache/metatron-sbomnix 0750 root root -"
    ];

    aether.openbao-agent.templates."metatron-sbomnix-clickhouse.pw" = {
      contents = ''{{ with secret "${cfg.secretPath}" }}{{ .Data.data.clickhouse_password }}{{ end }}'';
      perms = "0400";
      noNewline = true;
    };

    systemd.services.metatron-sbomnix = {
      description = "Metatron daily NixOS CycloneDX SBOM (sbomnix) & CVE (vulnxscan) publisher";
      after = [ "network-online.target" "nix-daemon.service" "vault-agent.service" ];
      wants = [ "network-online.target" "nix-daemon.service" "vault-agent.service" ];
      unitConfig.ConditionPathExists = "/run/secrets/metatron-sbomnix-clickhouse.pw";
      path = with pkgs; [
        sbomnix
        grype
        vulnix
        git
        nix
        coreutils
        gnutar
        gzip
      ];
      environment = {
        METATRON_SBOMNIX_REPO_URL = cfg.repoUrl;
        METATRON_CLICKHOUSE_URL = cfg.clickhouseUrl;
        METATRON_SBOMNIX_TARGETS = lib.concatStringsSep "," cfg.targets;
        METATRON_SBOMNIX_BUILDTIME = if cfg.buildtimeOnly then "1" else "0";
        XDG_CACHE_HOME = "/var/cache/metatron-sbomnix";
        NIX_CONFIG = "experimental-features = nix-command flakes";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${syncScript}";
        Nice = 15;
        IOSchedulingClass = "idle";
        CPUWeight = 20;
        MemoryMax = "6G";
        TimeoutStartSec = "4h";
      };
    };

    systemd.timers.metatron-sbomnix = {
      description = "Daily NixOS SBOM (sbomnix) and vulnerability (vulnxscan) scan";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "04:15";
        RandomizedDelaySec = "15m";
        Persistent = true;
      };
    };
  };
}
