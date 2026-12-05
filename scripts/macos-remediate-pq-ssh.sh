#!/usr/bin/env bash
# Remediate macOS OpenSSH classical KEX override (apple.conf / 100-macos.conf).
#
# macOS ships `/etc/ssh/ssh_config.d/100-macos.conf` (and legacy `apple.conf`)
# which can pin classical KEX (e.g., ecdh-sha2-nistp256) ahead of post-quantum
# hybrid key exchange (`mlkem768x25519-sha256`). OpenSSH applies first-match-wins
# semantics on `KexAlgorithms`, so installing `05-aether-pq-kex.conf` before
# `100-macos.conf` guarantees ML-KEM-768 hybrid PQ KEX is always negotiated first
# while keeping safe fallbacks for older peers.
#
# Usage:
#   ./scripts/macos-remediate-pq-ssh.sh --check     # Read-only audit (exit 0=PQ, 1=classical)
#   ./scripts/macos-remediate-pq-ssh.sh --dry-run   # Show exact files to write
#   sudo ./scripts/macos-remediate-pq-ssh.sh --apply # Install drop-ins, validate, reload sshd
set -euo pipefail

PQ_KEX="mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org"
SSH_CLIENT_DROPIN="/etc/ssh/ssh_config.d/05-aether-pq-kex.conf"
SSH_SERVER_DROPIN="/etc/ssh/sshd_config.d/05-aether-pq-kex.conf"

MODE="check"
case "${1:-}" in
  --check|"") MODE="check" ;;
  --dry-run)  MODE="dry-run" ;;
  --apply)    MODE="apply" ;;
  -h|--help)
    sed -n '2,15p' "$0"
    exit 0
    ;;
  *)
    echo "Unknown flag: $1 (expected --check | --dry-run | --apply)" >&2
    exit 2
    ;;
esac

CLIENT_CONTENT="# Managed by Aether Metatron (scripts/macos-remediate-pq-ssh.sh)
# Sorts ahead of /etc/ssh/ssh_config.d/100-macos.conf and apple.conf so
# post-quantum ML-KEM-768 hybrid KEX wins first-match evaluation.
Host *
    KexAlgorithms ${PQ_KEX}
"

SERVER_CONTENT="# Managed by Aether Metatron (scripts/macos-remediate-pq-ssh.sh)
# Sorts ahead of /etc/ssh/sshd_config.d/100-macos.conf so sshd prefers
# post-quantum ML-KEM-768 hybrid KEX while retaining curve25519 fallback.
KexAlgorithms ${PQ_KEX}
"

check_effective_kex() {
  local ok=0
  local client_kex
  client_kex="$(ssh -G localhost 2>/dev/null | awk '/^kexalgorithms / {print $2; exit}')"
  echo "Effective ssh client KexAlgorithms: ${client_kex:-<unknown>}"
  case "${client_kex}" in
    mlkem768x25519-sha256,*|mlkem768x25519-sha256)
      echo "  [OK] ssh client prefers mlkem768x25519-sha256"
      ;;
    *)
      echo "  [FAIL] ssh client does NOT prefer mlkem768x25519-sha256" >&2
      ok=1
      ;;
  esac

  if [ -x /usr/sbin/sshd ]; then
    local server_kex=""
    server_kex="$(/usr/sbin/sshd -T 2>/dev/null | awk '/^kexalgorithms / {print $2; exit}' || true)"
    if [ -n "${server_kex}" ]; then
      echo "Effective sshd server KexAlgorithms: ${server_kex}"
      case "${server_kex}" in
        mlkem768x25519-sha256,*|mlkem768x25519-sha256)
          echo "  [OK] sshd prefers mlkem768x25519-sha256"
          ;;
        *)
          echo "  [FAIL] sshd does NOT prefer mlkem768x25519-sha256" >&2
          ok=1
          ;;
      esac
    else
      echo "  [INFO] Run with sudo to inspect effective sshd -T output."
    fi
  fi
  return "${ok}"
}

if [ "${MODE}" = "check" ]; then
  check_effective_kex
  exit $?
fi

if [ "${MODE}" = "dry-run" ]; then
  echo "=== DRY-RUN: would write ${SSH_CLIENT_DROPIN} ==="
  printf '%s' "${CLIENT_CONTENT}"
  echo "=== DRY-RUN: would write ${SSH_SERVER_DROPIN} ==="
  printf '%s' "${SERVER_CONTENT}"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: --apply must be run as root (use sudo)." >&2
  exit 1
fi

# Verify local OpenSSH actually supports mlkem768x25519-sha256 before writing.
if ! ssh -Q kex 2>/dev/null | grep -qx "mlkem768x25519-sha256"; then
  echo "ERROR: Installed OpenSSH does not support mlkem768x25519-sha256 (upgrade macOS / OpenSSH >= 9.9)." >&2
  exit 1
fi

mkdir -p /etc/ssh/ssh_config.d /etc/ssh/sshd_config.d

tmp_server="$(mktemp)"
trap 'rm -f "${tmp_server}"' EXIT
printf '%s' "${SERVER_CONTENT}" > "${tmp_server}"

# Validate sshd syntax BEFORE installing to prevent SSH lockout.
/usr/sbin/sshd -t -f "${tmp_server}"

install -m 0644 -o root -g wheel <(printf '%s' "${CLIENT_CONTENT}") "${SSH_CLIENT_DROPIN}"
install -m 0600 -o root -g wheel "${tmp_server}" "${SSH_SERVER_DROPIN}"

# Validate full system sshd_config with drop-in in place
/usr/sbin/sshd -t

# Reload Remote Login (sshd) if enabled on macOS
if launchctl print system/com.openssh.sshd >/dev/null 2>&1; then
  launchctl kickstart -k system/com.openssh.sshd
  echo "Reloaded com.openssh.sshd cleanly."
fi

check_effective_kex
