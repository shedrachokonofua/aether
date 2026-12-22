#!/usr/bin/env python3
"""Offline test for Taskfile `nix:builder:start` memory guard.

Runs the real `task nix:builder:start` target with stub `ssh` and
`ansible-playbook` commands prepended to PATH. Records every ssh and
ansible-playbook invocation to a temporary log file and asserts:
  - enough memory (>= 12589934592 bytes) starts the VM (`qm start`)
  - low memory (< 12589934592 bytes) exits non-zero, skips `qm start`,
    and prints required bytes, value read, and NIX_BUILDER_SKIP_MEMORY_CHECK=1
  - unreadable memory (empty, non-numeric, wrong unit, failed ssh) exits
    non-zero, skips `qm start`, and prints required bytes, unreadable notice,
    and NIX_BUILDER_SKIP_MEMORY_CHECK=1
  - NIX_BUILDER_SKIP_MEMORY_CHECK=1 skips the memory read, prints a warning,
    and starts the VM
  - already running builder skips both the memory read and `qm start`

Never reaches a real host, VM, or Ansible playbook.
"""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
REQUIRED_BYTES = 12589934592
EXACT_KB = REQUIRED_BYTES // 1024  # 12294858 kB

SSH_STUB = """#!/usr/bin/env bash
set -eu
echo "ssh $*" >> "$STUB_LOG"
remote_cmd="${*: -1}"
case "$remote_cmd" in
  *"qm status"*)
    echo "status: ${STUB_VM_STATUS}"
    ;;
  *"meminfo"*)
    if [ "${STUB_MEMINFO_FAIL:-0}" = "1" ]; then
      exit 255
    fi
    printf '%s' "${STUB_MEMINFO_OUTPUT}"
    ;;
  *"qm start"*)
    echo "qm-start-issued" >> "$STUB_LOG"
    ;;
  *"true"*)
    exit 0
    ;;
  *"last-use"*)
    exit 0
    ;;
  *)
    echo "unexpected ssh command: $remote_cmd" >&2
    exit 99
    ;;
esac
"""

ANSIBLE_STUB = """#!/usr/bin/env bash
set -eu
echo "ansible-playbook $*" >> "$STUB_LOG"
exit 0
"""


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def write_executable(path: Path, content: str) -> None:
    path.write_text(content)
    mode = path.stat().st_mode
    path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def run_start_task(
    bin_dir: Path,
    log_path: Path,
    *,
    vm_status: str,
    meminfo_output: str = "",
    meminfo_fail: bool = False,
    skip_override: str | None = None,
) -> tuple[subprocess.CompletedProcess[str], str]:
    log_path.write_text("")
    env = os.environ.copy()
    env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
    env["STUB_LOG"] = str(log_path)
    env["STUB_VM_STATUS"] = vm_status
    env["STUB_MEMINFO_OUTPUT"] = meminfo_output
    env["STUB_MEMINFO_FAIL"] = "1" if meminfo_fail else "0"
    if skip_override is None:
        env.pop("NIX_BUILDER_SKIP_MEMORY_CHECK", None)
    else:
        env["NIX_BUILDER_SKIP_MEMORY_CHECK"] = skip_override

    proc = subprocess.run(
        ["task", "nix:builder:start"],
        cwd=str(REPO),
        env=env,
        check=False,
        capture_output=True,
        text=True,
    )
    return proc, log_path.read_text()


def check_case(name: str, condition: bool, detail: str) -> None:
    if not condition:
        fail(f"[{name}] {detail}")


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="nix-builder-start-test-") as tmp:
        tmp_path = Path(tmp)
        bin_dir = tmp_path / "bin"
        bin_dir.mkdir()
        log_path = tmp_path / "calls.log"
        write_executable(bin_dir / "ssh", SSH_STUB)
        write_executable(bin_dir / "ansible-playbook", ANSIBLE_STUB)

        # 1. Enough memory (~15 GB) and stopped -> qm start issued.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="stopped",
            meminfo_output="MemAvailable:   14648438 kB\n",
        )
        check_case("enough_memory_rc", proc.returncode == 0, f"rc={proc.returncode} stderr={proc.stderr}")
        check_case("enough_memory_started", "qm-start-issued" in log, f"expected qm start, log:\n{log}")
        check_case("enough_memory_checked", "meminfo" in log, f"expected meminfo read, log:\n{log}")
        check_case("enough_memory_cert", "ansible-playbook" in log, f"expected cert playbook, log:\n{log}")

        # 2. Exact boundary (12294858 kB == 12589934592 bytes) and stopped -> qm start issued.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="stopped",
            meminfo_output=f"MemAvailable:   {EXACT_KB} kB\n",
        )
        check_case("exact_boundary_rc", proc.returncode == 0, f"rc={proc.returncode} stderr={proc.stderr}")
        check_case("exact_boundary_started", "qm-start-issued" in log, f"expected qm start, log:\n{log}")

        # 3. Low memory (10e9 bytes -> 9765625 kB) and stopped -> fails, no qm start.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="stopped",
            meminfo_output="MemAvailable:    9765625 kB\n",
        )
        combined = proc.stdout + proc.stderr
        check_case("low_memory_rc", proc.returncode != 0, f"expected non-zero exit, stdout={proc.stdout}")
        check_case("low_memory_no_start", "qm-start-issued" not in log, f"unexpected qm start, log:\n{log}")
        check_case("low_memory_no_cert", "ansible-playbook" not in log, f"unexpected ansible-playbook, log:\n{log}")
        check_case("low_memory_req_bytes", str(REQUIRED_BYTES) in combined, f"missing required bytes in:\n{combined}")
        check_case("low_memory_read_val", "10000000000" in combined or "9765625" in combined, f"missing read value in:\n{combined}")
        check_case("low_memory_override", "NIX_BUILDER_SKIP_MEMORY_CHECK=1" in combined, f"missing override hint in:\n{combined}")

        # 4. One kB below required (12294857 kB) and stopped -> fails, no qm start.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="stopped",
            meminfo_output=f"MemAvailable:   {EXACT_KB - 1} kB\n",
        )
        check_case("one_kb_below_rc", proc.returncode != 0, f"expected non-zero exit, stdout={proc.stdout}")
        check_case("one_kb_below_no_start", "qm-start-issued" not in log, f"unexpected qm start, log:\n{log}")

        # 5. Unreadable memory cases (empty, non-numeric, wrong unit, ssh failure).
        unreadable_cases = [
            ("unreadable_empty", "", False),
            ("unreadable_non_numeric", "MemAvailable:   notanumber kB\n", False),
            ("unreadable_wrong_unit", "MemAvailable:   14648438 MB\n", False),
            ("unreadable_ssh_fail", "", True),
        ]
        for case_name, output, should_fail in unreadable_cases:
            proc, log = run_start_task(
                bin_dir,
                log_path,
                vm_status="stopped",
                meminfo_output=output,
                meminfo_fail=should_fail,
            )
            combined = proc.stdout + proc.stderr
            check_case(f"{case_name}_rc", proc.returncode != 0, f"expected non-zero exit, stdout={proc.stdout}")
            check_case(f"{case_name}_no_start", "qm-start-issued" not in log, f"unexpected qm start, log:\n{log}")
            check_case(f"{case_name}_req_bytes", str(REQUIRED_BYTES) in combined, f"missing required bytes in:\n{combined}")
            check_case(f"{case_name}_unreadable", "unreadable" in combined.lower(), f"missing unreadable notice in:\n{combined}")
            check_case(f"{case_name}_override", "NIX_BUILDER_SKIP_MEMORY_CHECK=1" in combined, f"missing override hint in:\n{combined}")

        # 6. Override skips check, prints warning, starts VM.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="stopped",
            meminfo_output="MemAvailable:    1000 kB\n",
            skip_override="1",
        )
        combined = proc.stdout + proc.stderr
        check_case("override_rc", proc.returncode == 0, f"rc={proc.returncode} stderr={proc.stderr}")
        check_case("override_started", "qm-start-issued" in log, f"expected qm start, log:\n{log}")
        check_case("override_skipped_read", "meminfo" not in log, f"expected meminfo skipped, log:\n{log}")
        check_case("override_warn", "warning" in combined.lower() or "skipping" in combined.lower(), f"missing warning in:\n{combined}")

        # 7. Already running builder skips memory read and qm start.
        proc, log = run_start_task(
            bin_dir,
            log_path,
            vm_status="running",
            meminfo_output="MemAvailable:    1000 kB\n",
        )
        check_case("running_rc", proc.returncode == 0, f"rc={proc.returncode} stderr={proc.stderr}")
        check_case("running_no_start", "qm-start-issued" not in log, f"unexpected qm start, log:\n{log}")
        check_case("running_no_meminfo", "meminfo" not in log, f"unexpected meminfo read, log:\n{log}")
        check_case("running_cert", "ansible-playbook" in log, f"expected cert playbook, log:\n{log}")

    print("ok: all nix:builder:start guard cases passed")


if __name__ == "__main__":
    main()
