"""Suricata counters as Prometheus metrics.

Each scrape opens Suricata's command socket, asks for `dump-counters` and
prints a small, fixed set of metrics. Standard library only.

The socket protocol is the one `suricatasc` speaks: a version message, then
one JSON command per line, each answered by one JSON document.
"""

import argparse
import json
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROTOCOL_VERSION = "0.2"

# (metric name, type, help, path into the dump-counters message)
METRICS = [
    ("suricata_uptime_seconds", "gauge", "Seconds since the engine started.", ("uptime",)),
    ("suricata_capture_packets_total", "counter", "Packets the kernel handed to the capture sockets.", ("capture", "kernel_packets")),
    ("suricata_capture_drops_total", "counter", "Packets the kernel dropped because the capture ring was full.", ("capture", "kernel_drops")),
    ("suricata_capture_errors_total", "counter", "Capture errors.", ("capture", "errors")),
    ("suricata_decoder_packets_total", "counter", "Packets decoded.", ("decoder", "pkts")),
    ("suricata_decoder_bytes_total", "counter", "Bytes decoded.", ("decoder", "bytes")),
    ("suricata_decoder_invalid_total", "counter", "Packets the decoder rejected as invalid.", ("decoder", "invalid")),
    ("suricata_alerts_total", "counter", "Alerts raised.", ("detect", "alert")),
    ("suricata_alerts_suppressed_total", "counter", "Alerts suppressed by thresholds.", ("detect", "alerts_suppressed")),
    ("suricata_alert_queue_overflow_total", "counter", "Alerts lost because a packet's alert queue was full.", ("detect", "alert_queue_overflow")),
    ("suricata_tcp_reassembly_gap_total", "counter", "Gaps in reassembled TCP streams (missed packets).", ("tcp", "reassembly_gap")),
    ("suricata_tcp_packets_on_wrong_thread_total", "counter", "TCP packets seen by a thread that does not own their flow.", ("tcp", "pkt_on_wrong_thread")),
    ("suricata_tcp_segment_memcap_drops_total", "counter", "TCP segments not stored because the reassembly memory cap was reached.", ("tcp", "segment_memcap_drop")),
    ("suricata_tcp_stream_depth_reached_total", "counter", "TCP streams that reached the reassembly depth.", ("tcp", "stream_depth_reached")),
    ("suricata_flow_memcap_total", "counter", "Flows refused because the flow memory cap was reached.", ("flow", "memcap")),
    ("suricata_flow_emergency_mode_entered_total", "counter", "Times the flow engine entered emergency mode.", ("flow", "emerg_mode_entered")),
    ("suricata_flow_memuse_bytes", "gauge", "Memory held by the flow table.", ("flow", "memuse")),
    ("suricata_tcp_memuse_bytes", "gauge", "Memory held by TCP session tracking.", ("tcp", "memuse")),
]


def dump_counters(socket_path, timeout):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(socket_path)

        def exchange(payload):
            conn.sendall(payload.encode())
            received = b""
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    raise ConnectionError("Suricata closed the command socket")
                received += chunk
                try:
                    return json.loads(received)
                except ValueError:
                    continue  # the answer is not complete yet

        for payload in (
            json.dumps({"version": PROTOCOL_VERSION}),
            json.dumps({"command": "dump-counters"}) + "\n",
        ):
            answer = exchange(payload)
            if answer.get("return") != "OK":
                raise RuntimeError(f"Suricata answered {answer.get('return')!r}")
        return answer["message"]


def lookup(counters, path):
    value = counters
    for key in path:
        if not isinstance(value, dict) or key not in value:
            return None
        value = value[key]
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def render(counters):
    lines = []

    def emit(name, kind, text, value):
        lines.extend([f"# HELP {name} {text}", f"# TYPE {name} {kind}", f"{name} {value}"])

    emit("suricata_up", "gauge", "1 when the command socket answered this scrape.", 0 if counters is None else 1)
    if counters is None:
        return "\n".join(lines) + "\n"

    for name, kind, text, path in METRICS:
        value = lookup(counters, path)
        if value is not None:
            emit(name, kind, text, value)

    engines = counters.get("detect", {}).get("engines") or [{}]
    for name, text, key in (
        ("suricata_rules_loaded", "Rules loaded by the detection engine.", "rules_loaded"),
        ("suricata_rules_failed", "Rules the detection engine could not load.", "rules_failed"),
    ):
        value = engines[0].get(key)
        if isinstance(value, int):
            emit(name, "gauge", text, value)

    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--socket", required=True, help="Suricata command socket")
    parser.add_argument("--listen-address", default="127.0.0.1")
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--timeout", type=float, default=5.0, help="seconds to wait for Suricata")
    args = parser.parse_args()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split("?", 1)[0] != "/metrics":
                self.send_error(404)
                return
            try:
                counters = dump_counters(args.socket, args.timeout)
            except (OSError, RuntimeError, ValueError, KeyError):
                # Suricata is down or restarting: report that, not a scrape error.
                counters = None
            body = render(counters).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass  # one line per scrape would only fill the journal

    ThreadingHTTPServer((args.listen_address, args.listen_port), Handler).serve_forever()


if __name__ == "__main__":
    main()
