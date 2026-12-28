#!/usr/bin/env python3
"""Decide which playbook-held Postfix messages are safe to release.

Reads `postqueue -j` JSONL records and filters strictly to messages that are:
  1. Currently in the `hold` queue, AND
  2. Listed in `--held-ids-file` (holds created by configure_proxmox_mail.yml).

A candidate message is safe to release when either:
  - All of its recipients are non-empty and local to the host, OR
  - Its envelope sender has a domain equal to, or a subdomain of, one of the
    accepted relay sender domains (e.g. `shdr.ch`, `home.shdr.ch`).

Pre-existing holds (not in `--held-ids-file`) are never released.
Kept-message output contains only host, queue ID, sender, and a fixed reason
code — never message content, recipient addresses, or queue delay reasons.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Iterable, TextIO

QUEUE_ID_RE = re.compile(r"^[A-Za-z0-9]+$")
DOMAIN_LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")


def normalize_domain(raw: str) -> str:
    """Normalize a DNS domain to lowercase without a trailing dot."""
    domain = raw.strip().lower()
    if domain.endswith("."):
        domain = domain[:-1]
    return domain


def is_valid_domain(domain: str) -> bool:
    """Return True when `domain` is a syntactically valid DNS name."""
    if not domain or len(domain) > 253 or any(ch.isspace() for ch in domain):
        return False
    labels = domain.split(".")
    return all(DOMAIN_LABEL_RE.match(label) for label in labels)


def strip_angle_brackets(addr: str) -> str:
    """Strip whitespace and one matching pair of `<...>` angle brackets."""
    cleaned = addr.strip()
    if cleaned.startswith("<") and cleaned.endswith(">"):
        cleaned = cleaned[1:-1].strip()
    return cleaned


def is_empty_sender(sender: str) -> bool:
    """Return True for a null/bounce envelope sender in `postqueue -j`."""
    cleaned = strip_angle_brackets(sender)
    return cleaned == "" or cleaned.upper() == "MAILER-DAEMON"


def extract_email_domain(addr: str) -> str | None:
    """Return the normalized domain of a single `local@domain` address."""
    cleaned = strip_angle_brackets(addr)
    if not cleaned or any(ch.isspace() for ch in cleaned):
        return None
    if cleaned.count("@") != 1:
        return None
    local_part, raw_domain = cleaned.split("@", 1)
    if not local_part:
        return None
    domain = normalize_domain(raw_domain)
    if not is_valid_domain(domain):
        return None
    return domain


def sender_domain_allowed(sender: str, allowed_domains: tuple[str, ...]) -> bool:
    """Return True when `sender` belongs to an allowed domain or subdomain."""
    if is_empty_sender(sender):
        return False
    domain = extract_email_domain(sender)
    if domain is None:
        return False
    return any(
        domain == allowed or domain.endswith("." + allowed)
        for allowed in allowed_domains
    )


def all_recipients_local(record: dict, local_domains: set[str]) -> bool:
    """Return True when there is >=1 recipient and every recipient is local."""
    recipients = record.get("recipients")
    if not isinstance(recipients, list) or len(recipients) == 0:
        return False
    for recipient in recipients:
        if not isinstance(recipient, dict):
            return False
        raw_addr = recipient.get("address")
        if not isinstance(raw_addr, str):
            return False
        addr = strip_angle_brackets(raw_addr)
        if not addr or any(ch.isspace() for ch in addr):
            return False
        if "@" not in addr:
            # Bare local recipient (for example, `root`).
            continue
        domain = extract_email_domain(addr)
        if domain is None or domain not in local_domains:
            return False
    return True


def classify_message(
    record: dict,
    allowed_domains: tuple[str, ...],
    local_domains: set[str],
) -> tuple[bool, str]:
    """Return `(safe_to_release, reason_code)` for a single held record."""
    raw_sender = record.get("sender")
    sender = raw_sender if isinstance(raw_sender, str) else ""
    if all_recipients_local(record, local_domains):
        return True, "local_recipients"
    if sender_domain_allowed(sender, allowed_domains):
        return True, "allowed_sender_domain"
    if is_empty_sender(sender):
        return False, "empty_sender_with_remote_or_unknown_recipient"
    return False, "disallowed_sender_domain"


def load_held_ids(path: Path) -> set[str]:
    """Read queue IDs recorded by this playbook; missing file means empty."""
    if not path.exists():
        return set()
    ids: set[str] = set()
    for line_no, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        qid = raw_line.strip()
        if not qid or qid.startswith("#"):
            continue
        if not QUEUE_ID_RE.match(qid):
            raise ValueError(f"Invalid queue ID on line {line_no} of {path}: {qid!r}")
        ids.add(qid)
    return ids


def parse_queue_records(stream: TextIO) -> Iterable[dict]:
    """Yield decoded JSON objects from a `postqueue -j` JSONL stream."""
    for line_no, raw_line in enumerate(stream, start=1):
        line = raw_line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError as exc:
            raise ValueError(f"Invalid JSON on line {line_no}: {exc.msg}") from exc
        if not isinstance(record, dict):
            raise ValueError(f"Expected JSON object on line {line_no}")
        yield record


def evaluate_queue(
    stream: TextIO,
    host: str,
    held_ids: set[str],
    allowed_domains: tuple[str, ...],
    local_domains: set[str],
) -> dict:
    """Partition held queue records into release IDs and kept summaries."""
    release_ids: list[str] = []
    kept: list[dict] = []
    preexisting_hold_ids: list[str] = []

    for record in parse_queue_records(stream):
        if record.get("queue_name") != "hold":
            continue
        qid = record.get("queue_id")
        if not isinstance(qid, str) or not QUEUE_ID_RE.match(qid):
            raise ValueError(f"Missing or invalid queue_id in hold record: {qid!r}")
        if qid not in held_ids:
            preexisting_hold_ids.append(qid)
            continue

        raw_sender = record.get("sender")
        sender = raw_sender if isinstance(raw_sender, str) else ""
        safe, reason = classify_message(record, allowed_domains, local_domains)
        if safe:
            release_ids.append(qid)
        else:
            kept.append(
                {
                    "host": host,
                    "queue_id": qid,
                    "sender": sender,
                    "reason": reason,
                }
            )

    return {
        "host": host,
        "release_ids": release_ids,
        "kept": kept,
        "preexisting_hold_ids": preexisting_hold_ids,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Filter playbook-held Postfix `postqueue -j` records for safe release."
    )
    parser.add_argument("--host", required=True, help="Host name for kept-message reports.")
    parser.add_argument(
        "--held-ids-file",
        required=True,
        type=Path,
        help="File containing queue IDs placed on hold by configure_proxmox_mail.yml.",
    )
    parser.add_argument(
        "--queue-file",
        type=Path,
        default=None,
        help="Optional path to `postqueue -j` output (reads stdin when omitted).",
    )
    parser.add_argument(
        "--allowed-domain",
        action="append",
        dest="allowed_domains",
        default=[],
        help="Allowed envelope sender domain (exact or subdomain). Repeatable.",
    )
    parser.add_argument(
        "--local-domain",
        action="append",
        dest="local_domains",
        default=[],
        help="Host-local destination domain for empty-sender recipient checks. Repeatable.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    allowed_domains = tuple(
        normalize_domain(d)
        for d in (args.allowed_domains or ["shdr.ch", "home.shdr.ch"])
        if d.strip()
    )
    for domain in allowed_domains:
        if not is_valid_domain(domain):
            print(f"Invalid --allowed-domain: {domain!r}", file=sys.stderr)
            return 2

    local_domains: set[str] = {"localhost", "localhost.localdomain"}
    for raw_domain in args.local_domains:
        for token in re.split(r"[,\s]+", raw_domain.strip()):
            domain = normalize_domain(token)
            if domain and is_valid_domain(domain):
                local_domains.add(domain)

    try:
        held_ids = load_held_ids(args.held_ids_file)
        if args.queue_file is not None:
            with args.queue_file.open("r", encoding="utf-8") as handle:
                result = evaluate_queue(handle, args.host, held_ids, allowed_domains, local_domains)
        else:
            result = evaluate_queue(sys.stdin, args.host, held_ids, allowed_domains, local_domains)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    json.dump(result, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
