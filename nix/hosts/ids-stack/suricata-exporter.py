"""Suricata counters and capture queue counters as Prometheus metrics.

Each scrape opens Suricata's command socket, asks for `dump-counters` and
prints a small, fixed set of metrics plus per-worker capture counters. When an
interface is given, it also reads per-receive-queue packet counts from the
kernel `netdev` Generic Netlink family (`NETDEV_CMD_QSTATS_GET`). Standard
library only.

The socket protocol is the one `suricatasc` speaks: a version message, then
one JSON command per line, each answered by one JSON document.
"""

import argparse
import json
import socket
import struct
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROTOCOL_VERSION = "0.2"

# Netlink and Generic Netlink constants (Linux v6.18.66 include/uapi/linux/).
NETLINK_GENERIC = 16
NLM_F_REQUEST = 0x01
NLM_F_MULTI = 0x02
NLM_F_DUMP_INTR = 0x10
NLM_F_ROOT = 0x100
NLM_F_MATCH = 0x200
NLM_F_DUMP = NLM_F_ROOT | NLM_F_MATCH

NLMSG_NOOP = 0x1
NLMSG_ERROR = 0x2
NLMSG_DONE = 0x3
NLMSG_OVERRUN = 0x4
NLMSG_HDRLEN = 16

NLA_F_NESTED = 1 << 15
NLA_F_NET_BYTEORDER = 1 << 14
NLA_TYPE_MASK = ~(NLA_F_NESTED | NLA_F_NET_BYTEORDER)
NLA_HDRLEN = 4

GENL_HDRLEN = 4
GENL_ID_CTRL = 0x10
CTRL_CMD_GETFAMILY = 3
CTRL_ATTR_FAMILY_ID = 1
CTRL_ATTR_FAMILY_NAME = 2

# netdev Generic Netlink family constants (include/uapi/linux/netdev.h).
NETDEV_CMD_QSTATS_GET = 12
NETDEV_QUEUE_TYPE_RX = 0
NETDEV_QSTATS_SCOPE_QUEUE = 1
NETDEV_A_QSTATS_IFINDEX = 1
NETDEV_A_QSTATS_QUEUE_TYPE = 2
NETDEV_A_QSTATS_QUEUE_ID = 3
NETDEV_A_QSTATS_SCOPE = 4
NETDEV_A_QSTATS_RX_PACKETS = 8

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


def nl_align(length):
    return (length + 3) & ~3


def pack_attr(attr_type, payload):
    nla_len = NLA_HDRLEN + len(payload)
    padded = nl_align(nla_len) - nla_len
    return struct.pack("=HH", nla_len, attr_type) + payload + (b"\x00" * padded)


def parse_attrs(payload):
    attrs = {}
    offset = 0
    end = len(payload)
    while offset < end:
        if end - offset < NLA_HDRLEN:
            raise ValueError("truncated netlink attribute header")
        nla_len, nla_type = struct.unpack_from("=HH", payload, offset)
        if nla_len < NLA_HDRLEN or offset + nla_len > end:
            raise ValueError(f"invalid netlink attribute length {nla_len}")
        attrs[nla_type & NLA_TYPE_MASK] = payload[offset + NLA_HDRLEN : offset + nla_len]
        offset += nl_align(nla_len)
    return attrs


def decode_nl_uint(value):
    if len(value) == 4:
        return struct.unpack("=I", value)[0]
    if len(value) == 8:
        return struct.unpack("=Q", value)[0]
    raise ValueError(f"invalid netlink uint length {len(value)}")


def send_genl(sock, msg_type, flags, seq, cmd, attrs, version=1):
    payload = struct.pack("=BBH", cmd, version, 0) + b"".join(attrs)
    header = struct.pack("=IHHII", NLMSG_HDRLEN + len(payload), msg_type, flags, seq, 0)
    sock.sendall(header + payload)


def read_genl_reply(sock, expected_seq, deadline, expect_dump):
    payloads = []
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("netlink reply timed out")
        sock.settimeout(remaining)
        datagram = sock.recv(65536)
        if not datagram:
            raise ConnectionError("netlink socket closed before reply completed")
        offset = 0
        end = len(datagram)
        while offset < end:
            if end - offset < NLMSG_HDRLEN:
                raise ValueError("truncated netlink message header")
            nlmsg_len, nlmsg_type, nlmsg_flags, nlmsg_seq, _ = struct.unpack_from(
                "=IHHII", datagram, offset
            )
            if nlmsg_len < NLMSG_HDRLEN or offset + nlmsg_len > end:
                raise ValueError(f"invalid netlink message length {nlmsg_len}")
            msg_payload = datagram[offset + NLMSG_HDRLEN : offset + nlmsg_len]
            offset += nl_align(nlmsg_len)

            if nlmsg_type == NLMSG_NOOP:
                continue
            if nlmsg_type == NLMSG_OVERRUN:
                raise RuntimeError("netlink message overrun")
            if nlmsg_type == NLMSG_ERROR:
                if len(msg_payload) < 4:
                    raise ValueError("truncated netlink error payload")
                err = struct.unpack_from("=i", msg_payload, 0)[0]
                if err != 0:
                    raise OSError(-err, f"netlink error {err}")
                raise RuntimeError("unexpected netlink error acknowledgement")
            if nlmsg_seq != expected_seq:
                raise ValueError(f"unexpected netlink sequence {nlmsg_seq}")
            if nlmsg_type == NLMSG_DONE:
                if len(msg_payload) >= 4:
                    err = struct.unpack_from("=i", msg_payload, 0)[0]
                    if err != 0:
                        raise OSError(-err, f"netlink dump error {err}")
                return payloads
            if nlmsg_flags & NLM_F_DUMP_INTR:
                raise RuntimeError("netlink dump interrupted")
            if len(msg_payload) < GENL_HDRLEN:
                raise ValueError("truncated generic netlink header")
            payloads.append(msg_payload[GENL_HDRLEN:])
            if not expect_dump and not (nlmsg_flags & NLM_F_MULTI):
                return payloads


def read_receive_queue_packets(interface, timeout):
    ifindex = socket.if_nametoindex(interface)
    deadline = time.monotonic() + timeout
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC) as sock:
        sock.bind((0, 0))
        send_genl(
            sock,
            GENL_ID_CTRL,
            NLM_F_REQUEST,
            1,
            CTRL_CMD_GETFAMILY,
            [pack_attr(CTRL_ATTR_FAMILY_NAME, b"netdev\x00")],
        )
        ctrl_replies = read_genl_reply(sock, 1, deadline, expect_dump=False)
        if not ctrl_replies:
            raise RuntimeError("missing netdev family reply")
        ctrl_attrs = parse_attrs(ctrl_replies[0])
        raw_family_id = ctrl_attrs.get(CTRL_ATTR_FAMILY_ID)
        if raw_family_id is None or len(raw_family_id) != 2:
            raise ValueError("missing or invalid netdev family id")
        family_id = struct.unpack("=H", raw_family_id)[0]

        send_genl(
            sock,
            family_id,
            NLM_F_REQUEST | NLM_F_DUMP,
            2,
            NETDEV_CMD_QSTATS_GET,
            [
                pack_attr(NETDEV_A_QSTATS_IFINDEX, struct.pack("=I", ifindex)),
                pack_attr(NETDEV_A_QSTATS_SCOPE, struct.pack("=I", NETDEV_QSTATS_SCOPE_QUEUE)),
            ],
        )
        replies = read_genl_reply(sock, 2, deadline, expect_dump=True)

    queues = {}
    for body in replies:
        attrs = parse_attrs(body)
        raw_ifindex = attrs.get(NETDEV_A_QSTATS_IFINDEX)
        if raw_ifindex is not None:
            if len(raw_ifindex) != 4:
                raise ValueError("invalid netdev qstats ifindex length")
            if struct.unpack("=I", raw_ifindex)[0] != ifindex:
                continue
        raw_qtype = attrs.get(NETDEV_A_QSTATS_QUEUE_TYPE)
        if raw_qtype is None or len(raw_qtype) != 4:
            raise ValueError("missing or invalid netdev qstats queue type")
        if struct.unpack("=I", raw_qtype)[0] != NETDEV_QUEUE_TYPE_RX:
            continue
        raw_qid = attrs.get(NETDEV_A_QSTATS_QUEUE_ID)
        if raw_qid is None or len(raw_qid) != 4:
            raise ValueError("missing or invalid netdev qstats queue id")
        raw_packets = attrs.get(NETDEV_A_QSTATS_RX_PACKETS)
        if raw_packets is None:
            continue
        queues[struct.unpack("=I", raw_qid)[0]] = decode_nl_uint(raw_packets)
    return sorted(queues.items())


def escape_label(value):
    return value.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def render(counters, queue_packets=None, interface=None):
    lines = []

    def emit(name, kind, text, value):
        lines.extend([f"# HELP {name} {text}", f"# TYPE {name} {kind}", f"{name} {value}"])

    def emit_labeled(name, kind, text, samples):
        if not samples:
            return
        lines.extend([f"# HELP {name} {text}", f"# TYPE {name} {kind}"])
        for labels, value in samples:
            formatted = ",".join(f'{k}="{escape_label(str(v))}"' for k, v in labels)
            lines.append(f"{name}{{{formatted}}} {value}")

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

    threads = counters.get("threads")
    if isinstance(threads, dict):
        worker_packets = []
        worker_drops = []
        for thread_name, thread_stats in sorted(threads.items()):
            if not isinstance(thread_name, str) or not isinstance(thread_stats, dict):
                continue
            packets = lookup(thread_stats, ("capture", "kernel_packets"))
            drops = lookup(thread_stats, ("capture", "kernel_drops"))
            if packets is not None:
                worker_packets.append(([("thread", thread_name)], packets))
            if drops is not None:
                worker_drops.append(([("thread", thread_name)], drops))
        emit_labeled(
            "suricata_worker_capture_packets_total",
            "counter",
            "Packets the kernel handed to each capture worker thread.",
            worker_packets,
        )
        emit_labeled(
            "suricata_worker_capture_drops_total",
            "counter",
            "Packets the kernel dropped for each capture worker thread.",
            worker_drops,
        )

    if interface and queue_packets:
        queue_samples = [
            ([("interface", interface), ("queue", queue_id)], packets)
            for queue_id, packets in queue_packets
        ]
        emit_labeled(
            "suricata_capture_queue_packets_total",
            "counter",
            "Packets received on each NIC receive queue of the capture interface.",
            queue_samples,
        )

    return "\n".join(lines) + "\n"


def make_handler(socket_path, interface, timeout):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split("?", 1)[0] != "/metrics":
                self.send_error(404)
                return
            try:
                counters = dump_counters(socket_path, timeout)
            except (OSError, RuntimeError, ValueError, KeyError):
                # Suricata is down or restarting: report that, not a scrape error.
                counters = None
            queue_packets = None
            if counters is not None and interface:
                try:
                    queue_packets = read_receive_queue_packets(interface, timeout)
                except (OSError, RuntimeError, ValueError):
                    # Leave existing and worker metrics intact when queue stats fail.
                    queue_packets = None
            body = render(counters, queue_packets=queue_packets, interface=interface).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass  # one line per scrape would only fill the journal

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--socket", required=True, help="Suricata command socket")
    parser.add_argument("--interface", help="Capture interface for netdev receive-queue counters")
    parser.add_argument("--listen-address", default="127.0.0.1")
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--timeout", type=float, default=5.0, help="seconds to wait for Suricata and netlink")
    args = parser.parse_args()

    handler = make_handler(args.socket, args.interface, args.timeout)
    ThreadingHTTPServer((args.listen_address, args.listen_port), handler).serve_forever()


if __name__ == "__main__":
    main()
