#!/usr/bin/env python3
"""Metatron Unexempt Canary & PQC Verifier Self-Check on `link`.

Proves two critical properties on demand (or from monitoring):
  1. Classical ES256/RS256 and forged BLAKE3-MAC headers are rejected (403)
     by `metatron-pqc-auth` (127.0.0.1:9455).
  2. Unexempt public requests (without `X-Metatron-Auth`) still trigger
     CrowdSec/AppSec WAF blocking (`403`/`429`).
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any


def http_status(url: str, headers: dict[str, str] | None = None, timeout: int = 8) -> tuple[int, str]:
    req = urllib.request.Request(url, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode("utf-8", errors="replace")


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify link PQC auth rejection & unexempt CrowdSec canary")
    parser.add_argument("--config", default="/etc/metatron/canary-check.json")
    parser.add_argument("--skip-public-canary", action="store_true", help="Only run local verifier negative checks")
    args = parser.parse_args()

    cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    failures: list[dict[str, Any]] = []
    results: list[dict[str, Any]] = []

    verifier_url = cfg["verifier_url"]
    for check in cfg.get("negative_auth_checks", []):
        code, body = http_status(
            verifier_url,
            headers={
                "X-Metatron-Auth": check["header"],
                "X-Metatron-Host": "tv.shdr.ch",
                "X-Metatron-Client-IP": "198.51.100.10",
            },
        )
        passed = code == check["expected_status"]
        if passed and "expected_error" in check:
            try:
                passed = json.loads(body).get("error") == check["expected_error"]
            except json.JSONDecodeError:
                passed = False
        row = {"check": check["name"], "status": code, "passed": passed}
        results.append(row)
        if not passed:
            failures.append(row)

    if not args.skip_public_canary:
        for probe in cfg.get("canary_probes", []):
            code, _ = http_status(
                probe["url"],
                headers={"User-Agent": "metatron-unexempt-canary/1"},
            )
            passed = code in probe["expected_status_in"]
            row = {"check": probe["name"], "status": code, "passed": passed}
            results.append(row)
            if not passed:
                failures.append(row)

    print(json.dumps({"passed": not failures, "results": results}, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
