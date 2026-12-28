#!/usr/bin/env python3
"""Publish cgroup v2 memory of the gateway services for node_exporter's textfile collector.

One run produces one complete snapshot of both services, or only the failure
metadata (success 0 and the attempt time). A snapshot keeps the time of its
collection, so consumers reject it when it is older than 300 seconds.

With --output-dir the snapshot atomically replaces the previous one. Without it
the snapshot goes to stdout and nothing is written. The exit status is nonzero
when the collection or the publication fails.
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile
import time

CADDY_UNIT = "caddy.service"
UNITS = (CADDY_UNIT, "aether-otel-edge-agent.service")
PROPERTIES = ("ActiveState", "ActiveEnterTimestampMonotonic", "ControlGroup", "InvocationID")
FILE_NAME = "aether_service_memory.prom"


class CollectionError(Exception):
    pass


def activation(systemctl, unit):
    """Return the systemd properties of the current activation of an active unit."""
    output = subprocess.run(
        [systemctl, "show", unit, "--property=" + ",".join(PROPERTIES)],
        check=True,
        stdout=subprocess.PIPE,
        universal_newlines=True,
        timeout=5,
    ).stdout
    values = dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
    if set(values) != set(PROPERTIES):
        raise CollectionError("%s: incomplete systemd properties" % unit)
    if values["ActiveState"] != "active":
        raise CollectionError("%s: not active (%s)" % (unit, values["ActiveState"]))
    if not re.fullmatch(r"[0-9a-f]{32}", values["InvocationID"]):
        raise CollectionError("%s: invalid InvocationID" % unit)
    if not re.fullmatch(r"[1-9][0-9]*", values["ActiveEnterTimestampMonotonic"]):
        raise CollectionError("%s: invalid activation time" % unit)
    group = values["ControlGroup"]
    if not group.startswith("/") or os.path.normpath(group) != group or os.path.basename(group) != unit:
        raise CollectionError("%s: invalid ControlGroup %r" % (unit, group))
    return values


def read_bytes(path):
    with open(path, encoding="ascii") as handle:
        text = handle.read()
    if not re.fullmatch(r"[0-9]+\n?", text):
        raise CollectionError("%s: not a byte count" % path)
    return int(text)


def collect(systemctl, cgroup_root):
    """Return the metric lines of one coherent collection."""
    before = {unit: activation(systemctl, unit) for unit in UNITS}
    current, peak = {}, {}
    for unit in UNITS:
        directory = cgroup_root + before[unit]["ControlGroup"]
        # current first: the peak read afterwards can never be legitimately lower.
        current[unit] = read_bytes(os.path.join(directory, "memory.current"))
        peak[unit] = read_bytes(os.path.join(directory, "memory.peak"))
        if peak[unit] < current[unit]:
            raise CollectionError("%s: memory.peak is below memory.current" % unit)

    # systemd stamps activations with CLOCK_MONOTONIC, in microseconds.
    started = int(before[CADDY_UNIT]["ActiveEnterTimestampMonotonic"]) / 1e6
    age = time.clock_gettime(time.CLOCK_MONOTONIC) - started
    if age < 0:
        raise CollectionError("%s: activation time is in the future" % CADDY_UNIT)

    for unit in UNITS:
        if activation(systemctl, unit) != before[unit]:
            raise CollectionError("%s: activation changed during the collection" % unit)

    lines = []
    for name, readings, help_text in (
        ("aether_service_memory_current_bytes", current, "cgroup v2 memory.current of the unit."),
        ("aether_service_memory_peak_bytes", peak, "cgroup v2 memory.peak of the unit."),
    ):
        lines += gauge(name, help_text, [('{unit="%s"}' % unit, readings[unit]) for unit in UNITS])
    lines += gauge(
        "aether_caddy_activation_age_seconds",
        "Seconds since the current Caddy activation.",
        [("", "%.3f" % age)],
    )
    lines += gauge(
        "aether_caddy_activation_info",
        "Current Caddy systemd InvocationID.",
        [('{invocation_id="%s"}' % before[CADDY_UNIT]["InvocationID"], 1)],
    )
    return lines


def gauge(name, help_text, samples):
    return ["# HELP %s %s" % (name, help_text), "# TYPE %s gauge" % name] + [
        "%s%s %s" % (name, labels, value) for labels, value in samples
    ]


def publish(directory, text):
    """Atomically replace the snapshot. The temporary name is not *.prom, so it is never scraped."""
    descriptor, temporary = tempfile.mkstemp(dir=directory, prefix=".", suffix=".tmp")
    try:
        with os.fdopen(descriptor, "w", encoding="ascii") as handle:
            handle.write(text)
            # node_exporter runs as a DynamicUser; mkstemp creates 0600.
            os.fchmod(handle.fileno(), 0o644)
        os.replace(temporary, os.path.join(directory, FILE_NAME))
    except BaseException:
        os.unlink(temporary)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output-dir")
    parser.add_argument("--systemctl", default="systemctl")
    parser.add_argument("--cgroup-root", default="/sys/fs/cgroup")
    arguments = parser.parse_args()

    attempted = time.time()
    try:
        lines = collect(arguments.systemctl, arguments.cgroup_root)
        success = 1
    except (CollectionError, OSError, UnicodeError, subprocess.SubprocessError) as error:
        print("collection failed: %s" % error, file=sys.stderr)
        lines = []
        success = 0
    lines += gauge(
        "aether_service_memory_collection_success",
        "1 for a complete coherent collection, otherwise 0.",
        [("", success)],
    )
    lines += gauge(
        "aether_service_memory_collection_timestamp_seconds",
        "Unix time of this collection attempt.",
        [("", "%.3f" % attempted)],
    )
    text = "\n".join(lines) + "\n"

    if arguments.output_dir:
        publish(arguments.output_dir, text)
    else:
        sys.stdout.write(text)
    return 0 if success else 1


if __name__ == "__main__":
    sys.exit(main())
