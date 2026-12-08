#!/usr/bin/env python3
"""Check the home gateway's planned Caddy shutdown budget offline."""

from pathlib import Path
import shlex
import sys


TEMPLATE = (
    Path(__file__).resolve().parent.parent
    / "ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2"
)


def check(text):
    depth = 0
    global_blocks = 0
    in_global = False
    grace_periods = []
    errors = []

    for number, line in enumerate(text.splitlines(), 1):
        lexer = shlex.shlex(line, posix=True)
        lexer.whitespace_split = True
        lexer.commenters = "#"
        tokens = list(lexer)
        if not tokens:
            continue

        if depth == 0 and tokens == ["{"]:
            global_blocks += 1
            in_global = True
        if tokens[0] == "grace_period":
            grace_periods.append((number, tokens, in_global and depth == 1))
        if tokens[0] == "shutdown_delay":
            errors.append(f"line {number}: shutdown_delay must be unset")

        # Only standalone braces delimit Caddy blocks; placeholders and Jinja
        # expressions contain braces within tokens and must not affect depth.
        for token in tokens:
            if token == "{":
                depth += 1
            elif token == "}":
                depth -= 1
                if depth < 0:
                    errors.append(f"line {number}: unexpected closing brace")
                    depth = 0
                if depth == 0:
                    in_global = False

    if depth:
        errors.append("unclosed Caddy block")
    if global_blocks != 1:
        errors.append(f"expected one standalone global block, found {global_blocks}")
    if len(grace_periods) != 1:
        errors.append(f"expected one grace_period directive, found {len(grace_periods)}")
    elif grace_periods[0][1:] != (["grace_period", "5s"], True):
        errors.append(
            f"line {grace_periods[0][0]}: expected grace_period 5s as a direct global option"
        )
    return errors


def main():
    try:
        errors = check(TEMPLATE.read_text())
    except (OSError, ValueError) as exc:
        errors = [str(exc)]
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print("home gateway Caddy grace period: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
