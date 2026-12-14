#!/usr/bin/env python3
"""Offline check that Trivy scan containers stay off the ARM pool.

Reads tofu/k8s-platform/security_observability.tf and kyverno.tf as text.
Brace-matches the scanner `trivy = { ... }` block inside
resource "helm_release" "trivy_operator" (not the operator's own resources)
and fails if that request would still fit the 512Mi ARM cap, if the limit
is not 1Gi, if the rollout hint does not match the request, or if
arm-pool-guardrails no longer compares against quantity("512Mi").

Usage:
  python3 scripts/test-trivy-scan-placement.py
  python3 scripts/test-trivy-scan-placement.py --path /tmp/old-security_observability.tf

Exit 0 when every assertion holds, 1 otherwise. Stdlib only.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_SECURITY = REPO / "tofu/k8s-platform/security_observability.tf"
KYVERNO = REPO / "tofu/k8s-platform/kyverno.tf"

ARM_CAP = "512Mi"
LIMIT_MEMORY = "1Gi"
HINT_CPU = "25m"
ARM_GUARDRAIL = 'quantity(c.resources.requests["memory"]).compareTo(quantity("512Mi")) <= 0'

_QTY = re.compile(r"^(\d+(?:\.\d+)?)(Ki|Mi|Gi|Ti|Pi|Ei|[kMGTP]i?)?$")
_BINARY = {"Ki": 1024, "Mi": 1024**2, "Gi": 1024**3, "Ti": 1024**4, "Pi": 1024**5, "Ei": 1024**6}
_DECIMAL = {"k": 1000, "M": 1000**2, "G": 1000**3, "T": 1000**4, "P": 1000**5, "E": 1000**6}


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_quantity(raw: str) -> int:
    text = raw.strip().strip('"').strip("'")
    match = _QTY.fullmatch(text)
    if not match:
        fail(f"cannot parse Kubernetes memory quantity {raw!r}")
    number = float(match.group(1))
    suffix = match.group(2) or ""
    if suffix in _BINARY:
        scale = _BINARY[suffix]
    elif suffix in _DECIMAL:
        scale = _DECIMAL[suffix]
    elif suffix == "":
        scale = 1
    else:
        fail(f"unsupported memory suffix in {raw!r}")
    return int(number * scale)


def find_matching_brace(text: str, open_at: int) -> int:
    if text[open_at] != "{":
        fail(f"expected '{{' at offset {open_at}")
    depth = 0
    in_string: str | None = None
    escape = False
    line_comment = False
    block_comment = False
    i = open_at
    while i < len(text):
        ch = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if line_comment:
            if ch == "\n":
                line_comment = False
            i += 1
            continue
        if block_comment:
            if ch == "*" and nxt == "/":
                block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_string:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == in_string:
                in_string = None
            i += 1
            continue
        if ch == "#":
            line_comment = True
            i += 1
            continue
        if ch == "/" and nxt == "/":
            line_comment = True
            i += 2
            continue
        if ch == "/" and nxt == "*":
            block_comment = True
            i += 2
            continue
        if ch in ("'", '"'):
            in_string = ch
            i += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    fail("unbalanced braces while matching a block")


def extract_resource(text: str, type_name: str, name: str) -> str:
    pattern = re.compile(
        rf'resource\s+"{re.escape(type_name)}"\s+"{re.escape(name)}"\s*\{{'
    )
    match = pattern.search(text)
    if not match:
        fail(f'resource "{type_name}" "{name}" not found')
    close = find_matching_brace(text, match.end() - 1)
    return text[match.start() : close + 1]


def extract_assignment_block(text: str, key: str) -> str:
    """Return the body of the first `key = { ... }` assignment, braces excluded."""
    pattern = re.compile(rf"(?:^|\n)([ \t]*){re.escape(key)}\s*=\s*\{{")
    match = pattern.search(text)
    if not match:
        fail(f"assignment {key} = {{ ... }} not found")
    open_at = match.end() - 1
    close = find_matching_brace(text, open_at)
    return text[open_at + 1 : close]


def string_attr(block: str, key: str) -> str:
    match = re.search(rf'{re.escape(key)}\s*=\s*"([^"]*)"', block)
    if not match:
        fail(f'attribute {key} = "..." not found')
    return match.group(1)


def check_security(path: Path) -> None:
    text = path.read_text()
    release = extract_resource(text, "helm_release", "trivy_operator")
    trivy = extract_assignment_block(release, "trivy")
    resources = extract_assignment_block(trivy, "resources")
    requests = extract_assignment_block(resources, "requests")
    limits = extract_assignment_block(resources, "limits")

    request_cpu = string_attr(requests, "cpu")
    request_memory = string_attr(requests, "memory")
    limit_memory = string_attr(limits, "memory")

    request_bytes = parse_quantity(request_memory)
    limit_bytes = parse_quantity(limit_memory)
    cap_bytes = parse_quantity(ARM_CAP)
    expected_limit = parse_quantity(LIMIT_MEMORY)

    if request_cpu != HINT_CPU:
        fail(f"trivy requests.cpu is {request_cpu!r}, expected {HINT_CPU!r}")
    if request_bytes <= cap_bytes:
        fail(
            f"trivy requests.memory {request_memory} ({request_bytes} bytes) "
            f"is not strictly greater than {ARM_CAP} ({cap_bytes} bytes)"
        )
    if request_bytes > limit_bytes:
        fail(
            f"trivy requests.memory {request_memory} exceeds limits.memory {limit_memory}"
        )
    if limit_bytes != expected_limit:
        fail(f"trivy limits.memory is {limit_memory!r}, expected {LIMIT_MEMORY!r}")

    expected_hint = f"{HINT_CPU}-{request_memory}"
    hint_match = re.search(r'trivyScannerResourceHints\s*=\s*"([^"]*)"', text)
    if not hint_match:
        fail("trivyScannerResourceHints assignment not found")
    hint = hint_match.group(1)
    if hint != expected_hint:
        fail(
            f"trivyScannerResourceHints is {hint!r}, expected {expected_hint!r} "
            f"('25m-' plus requests.memory {request_memory!r})"
        )


def check_kyverno(path: Path) -> None:
    text = extract_resource(path.read_text(), "kubectl_manifest", "kyverno_arm_pool_guardrails_cel")
    if not re.search(r'name\s*=\s*"arm-pool-guardrails"', text):
        fail('kyverno.tf has no arm-pool-guardrails policy name')
    if ARM_GUARDRAIL not in text.replace(r'\"', '"'):
        fail(
            "kyverno.tf arm-pool-guardrails no longer compares container request "
            'memory against quantity("512Mi")'
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--path",
        type=Path,
        default=DEFAULT_SECURITY,
        help="security_observability.tf to check (default: checkout copy); kyverno.tf stays the checkout copy",
    )
    args = parser.parse_args()
    security = args.path
    if not security.is_file():
        fail(f"security file not found: {security}")
    if not KYVERNO.is_file():
        fail(f"kyverno file not found: {KYVERNO}")
    check_security(security)
    check_kyverno(KYVERNO)
    print(
        f"ok: scanner request exceeds {ARM_CAP}, limit is {LIMIT_MEMORY}, "
        "rollout hint matches, arm-pool-guardrails still caps at 512Mi"
    )


if __name__ == "__main__":
    main()
