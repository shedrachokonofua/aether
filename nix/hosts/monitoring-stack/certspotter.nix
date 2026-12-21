# SSLMate certspotter — Certificate Transparency Monitor on monitoring-stack
#
# Continuously monitors Qualified/Usable/ReadOnly CT logs (RFC 6962 & static-ct-api)
# with `-start_at_end` for `.shdr.ch` and `.attain.ing`. On every event
# (`discovered_cert`, `malformed_cert`, `error`), the hook script posts a structured
# JSONEachRow record directly into local ClickHouse `metatron.ct_cert_discoveries`
# using the least-privilege `metatron` ClickHouse account and increments local
# Prometheus counters exposed on 127.0.0.1:9443/metrics.
{ config, lib, pkgs, facts, ... }:

let
  rehearsal = config.aether.monitoring-stack.rehearsal;
  chPort = facts.vm.monitoring_stack.ports.clickhouse;
  metricsPort = 9443;

  watchlist = pkgs.writeText "certspotter-watchlist" ''
    .shdr.ch
    .attain.ing
  '';

  kv = path: field: ''{{ with secret "kv/data/aether/${path}" }}{{ .Data.data.${field} }}{{ end }}'';

  waitForSecret = pkgs.writeShellScript "wait-for-certspotter-secret" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      [ -s /run/secrets/certspotter-clickhouse.pw ] && exit 0
      ${pkgs.coreutils}/bin/sleep 2
    done
    echo "/run/secrets/certspotter-clickhouse.pw not rendered by vault-agent" >&2
    exit 1
  '';

  # Hook invoked by certspotter (`-script`). Reads the ClickHouse password from
  # the 0400 file in-process (never via argv) and posts to local ClickHouse.
  hookScript = pkgs.writers.writePython3 "certspotter-clickhouse-hook" {
    flakeIgnore = [ "E501" ];
  } ''
    import datetime
    import json
    import os
    import pathlib
    import sys
    import urllib.error
    import urllib.parse
    import urllib.request

    STATE_DIR = pathlib.Path(
        os.environ.get("METATRON_CERTSPOTTER_STATE_DIR", "/var/lib/certspotter")
    )
    STATS_FILE = STATE_DIR / "hook_stats.json"
    PW_FILE = pathlib.Path("/run/secrets/certspotter-clickhouse.pw")
    CH_URL = "http://127.0.0.1:${toString chPort}/"


    def parse_rfc3339_ch(value):
        if not value:
            return None
        v = value.strip()
        if not v:
            return None
        try:
            dt = datetime.datetime.fromisoformat(v.replace("Z", "+00:00"))
            dt = dt.astimezone(datetime.timezone.utc)
            return dt.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
        except ValueError:
            return None


    def load_cert_json(path_str):
        if not path_str:
            return {}
        try:
            with open(path_str, "r", encoding="utf-8") as fh:
                data = json.load(fh)
                return data if isinstance(data, dict) else {}
        except Exception:
            return {}


    def bump_stats(event_name, ok):
        stats = {
            "events_total": {},
            "clickhouse_errors_total": 0,
            "last_event_unixtime": 0,
        }
        try:
            if STATS_FILE.exists():
                loaded = json.loads(STATS_FILE.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    stats.update(loaded)
        except Exception:
            pass
        ev_map = stats.setdefault("events_total", {})
        ev_map[event_name] = int(ev_map.get(event_name, 0)) + 1
        if not ok:
            stats["clickhouse_errors_total"] = (
                int(stats.get("clickhouse_errors_total", 0)) + 1
            )
        stats["last_event_unixtime"] = int(
            datetime.datetime.now(datetime.timezone.utc).timestamp()
        )
        tmp = STATS_FILE.with_suffix(".json.tmp")
        try:
            tmp.write_text(json.dumps(stats), encoding="utf-8")
            tmp.replace(STATS_FILE)
        except Exception as exc:
            print(f"certspotter hook stats write failed: {exc}", file=sys.stderr)


    def main():
        event = os.environ.get("EVENT", "unknown")
        cert_json = load_cert_json(os.environ.get("JSON_FILENAME", ""))
        now_utc = datetime.datetime.now(datetime.timezone.utc)
        entry_idx_raw = os.environ.get("ENTRY_INDEX", "0").strip()
        try:
            entry_index = int(entry_idx_raw) if entry_idx_raw else 0
        except ValueError:
            entry_index = 0

        not_before = parse_rfc3339_ch(
            os.environ.get("NOT_BEFORE_RFC3339") or cert_json.get("not_before")
        )
        not_after = parse_rfc3339_ch(
            os.environ.get("NOT_AFTER_RFC3339") or cert_json.get("not_after")
        )

        row = {
            "observed_at": now_utc.strftime("%Y-%m-%d %H:%M:%S.%f")[:-3],
            "event": event,
            "watch_item": os.environ.get("WATCH_ITEM", ""),
            "dns_names": cert_json.get("dns_names", []) or [],
            "ip_addresses": cert_json.get("ip_addresses", []) or [],
            "tbs_sha256": os.environ.get("TBS_SHA256") or cert_json.get("tbs_sha256") or "",
            "cert_sha256": os.environ.get("CERT_SHA256", ""),
            "pubkey_sha256": os.environ.get("PUBKEY_SHA256") or cert_json.get("pubkey_sha256") or "",
            "serial": os.environ.get("SERIAL", ""),
            "subject_dn": os.environ.get("SUBJECT_DN", ""),
            "issuer_dn": os.environ.get("ISSUER_DN", ""),
            "not_before": not_before,
            "not_after": not_after,
            "log_uri": os.environ.get("LOG_URI", ""),
            "entry_index": entry_index,
            "summary": os.environ.get("SUMMARY", ""),
            "parse_error": os.environ.get("PARSE_ERROR", ""),
            "authorized": 0,
            "raw_json": json.dumps(cert_json, separators=(",", ":")),
        }

        password = PW_FILE.read_text(encoding="utf-8").strip()
        query = urllib.parse.quote(
            "INSERT INTO metatron.ct_cert_discoveries FORMAT JSONEachRow"
        )
        req = urllib.request.Request(
            f"{CH_URL}?query={query}",
            data=(json.dumps(row) + "\n").encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "X-ClickHouse-User": "metatron",
                "X-ClickHouse-Key": password,
            },
            method="POST",
        )

        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                resp.read()
            bump_stats(event, True)
        except urllib.error.URLError as exc:
            bump_stats(event, False)
            print(f"certspotter hook ClickHouse POST failed: {exc}", file=sys.stderr)
            sys.exit(1)


    if __name__ == "__main__":
        main()
  '';

  # Lightweight loopback-only Prometheus exporter serving certspotter-metrics
  # (if bundled by pkgs.certspotter) plus hook discovery counters and log-state
  # health metrics from /var/lib/certspotter.
  metricsServer = pkgs.writers.writePython3 "certspotter-metrics-exporter" {
    flakeIgnore = [ "E501" ];
  } ''
    import http.server
    import json
    import os
    import pathlib
    import subprocess

    STATE_DIR = pathlib.Path("/var/lib/certspotter")
    STATS_FILE = STATE_DIR / "hook_stats.json"
    CERTSPOTTER_METRICS_BIN = "${pkgs.certspotter}/bin/certspotter-metrics"


    def render_metrics():
        lines = []
        if os.path.isfile(CERTSPOTTER_METRICS_BIN) and os.access(
            CERTSPOTTER_METRICS_BIN, os.X_OK
        ):
            try:
                proc = subprocess.run(
                    [CERTSPOTTER_METRICS_BIN, "-state_dir", str(STATE_DIR)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                if proc.returncode == 0 and proc.stdout.strip():
                    lines.append(proc.stdout.strip())
            except Exception:
                pass

        logs_dir = STATE_DIR / "logs"
        log_count = 0
        newest_mtime = 0
        if logs_dir.is_dir():
            for entry in logs_dir.iterdir():
                if entry.is_dir():
                    log_count += 1
                    try:
                        st = entry.stat()
                        if st.st_mtime > newest_mtime:
                            newest_mtime = int(st.st_mtime)
                    except OSError:
                        pass

        stats = {}
        try:
            if STATS_FILE.exists():
                stats = json.loads(STATS_FILE.read_text(encoding="utf-8"))
        except Exception:
            stats = {}

        lines.append(
            "# HELP metatron_certspotter_monitored_logs Number of CT logs tracked in state_dir."
        )
        lines.append("# TYPE metatron_certspotter_monitored_logs gauge")
        lines.append(f"metatron_certspotter_monitored_logs {log_count}")

        lines.append(
            "# HELP metatron_certspotter_state_last_update_timestamp_seconds Latest mtime across tracked CT logs."
        )
        lines.append(
            "# TYPE metatron_certspotter_state_last_update_timestamp_seconds gauge"
        )
        lines.append(
            f"metatron_certspotter_state_last_update_timestamp_seconds {newest_mtime}"
        )

        lines.append(
            "# HELP metatron_certspotter_hook_events_total Total CT events handled by ClickHouse hook."
        )
        lines.append("# TYPE metatron_certspotter_hook_events_total counter")
        ev_map = stats.get("events_total", {})
        if not ev_map:
            lines.append('metatron_certspotter_hook_events_total{event="discovered_cert"} 0')
        else:
            for ev_name, count in sorted(ev_map.items()):
                safe_ev = str(ev_name).replace("\\", "\\\\").replace('"', '\\"')
                lines.append(
                    f'metatron_certspotter_hook_events_total{{event="{safe_ev}"}} {int(count)}'
                )

        lines.append(
            "# HELP metatron_certspotter_hook_clickhouse_errors_total ClickHouse POST failures from certspotter hook."
        )
        lines.append(
            "# TYPE metatron_certspotter_hook_clickhouse_errors_total counter"
        )
        lines.append(
            f"metatron_certspotter_hook_clickhouse_errors_total {int(stats.get('clickhouse_errors_total', 0))}"
        )

        lines.append(
            "# HELP metatron_certspotter_last_event_timestamp_seconds Unix timestamp of last CT hook event."
        )
        lines.append("# TYPE metatron_certspotter_last_event_timestamp_seconds gauge")
        lines.append(
            f"metatron_certspotter_last_event_timestamp_seconds {int(stats.get('last_event_unixtime', 0))}"
        )
        lines.append(
            "# HELP metatron_certspotter_exporter_up Certspotter metrics exporter health."
        )
        lines.append("# TYPE metatron_certspotter_exporter_up gauge")
        lines.append("metatron_certspotter_exporter_up 1")
        return "\n".join(lines) + "\n"


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/metrics":
                self.send_response(404)
                self.end_headers()
                return
            body = render_metrics().encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            return


    def main():
        server = http.server.ThreadingHTTPServer(("127.0.0.1", ${toString metricsPort}), Handler)
        server.serve_forever()


    if __name__ == "__main__":
        main()
  '';
in
{
  users.groups.certspotter = { };
  users.users.certspotter = {
    isSystemUser = true;
    group = "certspotter";
    home = "/var/lib/certspotter";
    description = "SSLMate certspotter CT monitor";
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/certspotter 0750 certspotter certspotter -"
    "d /var/cache/certspotter 0750 certspotter certspotter -"
  ];

  aether.openbao-agent.templates."certspotter-clickhouse.pw" = {
    contents = kv "monitoring-stack" "metatron_clickhouse_password";
    perms = "0400";
    user = "certspotter";
    group = "certspotter";
    noNewline = true;
  };

  systemd.services.certspotter = {
    description = "SSLMate certspotter Certificate Transparency monitor (.shdr.ch, .attain.ing)";
    after = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    wants = [ "network-online.target" "clickhouse.service" "vault-agent.service" ];
    wantedBy = lib.mkIf (!rehearsal) [ "multi-user.target" ];
    environment = {
      CERTSPOTTER_STATE_DIR = "/var/lib/certspotter";
      CERTSPOTTER_CACHE_DIR = "/var/cache/certspotter";
      METATRON_CERTSPOTTER_STATE_DIR = "/var/lib/certspotter";
    };
    serviceConfig = {
      Type = "simple";
      User = "certspotter";
      Group = "certspotter";
      ExecStartPre = [ "${waitForSecret}" ];
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.certspotter}/bin/certspotter"
        "-start_at_end"
        "-state_dir" "/var/lib/certspotter"
        "-watchlist" "${watchlist}"
        "-script" "${hookScript}"
      ];
      Restart = "always";
      RestartSec = "30s";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [
        "/var/lib/certspotter"
        "/var/cache/certspotter"
      ];
      ReadOnlyPaths = [
        "/run/secrets/certspotter-clickhouse.pw"
      ];
      CapabilityBoundingSet = "";
      # 256M OOM-killed it 280-960 times a day from 2026-12-10, and the file
      # refaults near the cap read up to ~10 TB/day from the root disk. 1G is a
      # starting point: no run had lived long enough to show its real peak.
      MemoryMax = "1G";
      CPUQuota = "25%";
    };
  };

  systemd.services.certspotter-metrics-exporter = {
    description = "Prometheus metrics exporter for SSLMate certspotter (loopback only)";
    after = [ "network.target" "certspotter.service" ];
    wantedBy = lib.mkIf (!rehearsal) [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      User = "certspotter";
      Group = "certspotter";
      ExecStart = "${metricsServer}";
      Restart = "always";
      RestartSec = "10s";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadOnlyPaths = [ "/var/lib/certspotter" ];
      CapabilityBoundingSet = "";
      MemoryMax = "64M";
      CPUQuota = "10%";
    };
  };

  aether.otel-agent.prometheusScrapeConfigs = lib.mkIf (!rehearsal) (lib.mkAfter [
    {
      job_name = "certspotter";
      scrape_interval = "60s";
      metrics_path = "/metrics";
      targets = [ "127.0.0.1:${toString metricsPort}" ];
    }
  ]);
}
