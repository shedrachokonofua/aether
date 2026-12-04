#!/usr/bin/env bash
# Copy the step-ca state from the Fedora guest to the NixOS guest.
#
#   step-ca-migrate.sh keys     the four online secrets (never printed)
#   step-ca-migrate.sh db       the badger database (stop the source first for
#                               a consistent copy; a live copy is a rehearsal)
#   step-ca-migrate.sh compare  sha256 of each secret on both sides, side by side
#
# root_ca_key, intermediate_ca_key.old and provisioner-password.txt are not
# copied: the running CA does not read them (see nix/hosts/oracle/step-ca).
#
# Needs the operator's SSH certificate in the agent (task login). The data goes
# guest to guest through this machine and is not written to disk here.
set -euo pipefail

SRC=${STEP_CA_SRC:-$(yq '.step_ca.ip' config/vm.yml)}
DST=${STEP_CA_DST:-$(yq '.step_ca_nixos.ip' config/vm.yml)}
SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
FILES="intermediate_ca_key ssh_host_ca_key ssh_user_ca_key password.txt"

case "${1:-}" in
  keys)
    $SSH root@"$DST" 'install -d -m 0700 -o root -g root /etc/step-ca/secrets'
    $SSH root@"$SRC" "tar -C /etc/step-ca/secrets -cf - $FILES" \
      | $SSH root@"$DST" 'tar -C /etc/step-ca/secrets -xf - --no-same-owner && chown root:root /etc/step-ca/secrets/* && chmod 0600 /etc/step-ca/secrets/*'
    echo "copied: $FILES"
    ;;
  db)
    $SSH root@"$DST" 'systemctl stop step-ca.service 2>/dev/null || true; install -d -m 0700 /var/lib/step-ca/db; rm -rf /var/lib/step-ca/db/*'
    $SSH root@"$SRC" 'tar -C /etc/step-ca/db -cf - .' \
      | $SSH root@"$DST" 'tar -C /var/lib/step-ca/db -xf - --no-same-owner && chown -R step-ca:step-ca /var/lib/step-ca && chmod 0700 /var/lib/step-ca/db'
    $SSH root@"$DST" 'du -sh /var/lib/step-ca/db; ls /var/lib/step-ca/db'
    ;;
  compare)
    for f in $FILES; do
      a=$($SSH root@"$SRC" "sha256sum /etc/step-ca/secrets/$f" | cut -c1-16)
      b=$($SSH root@"$DST" "sha256sum /etc/step-ca/secrets/$f" | cut -c1-16)
      [ "$a" = "$b" ] && echo "same   $f $a" || { echo "DIFFER $f $a $b"; exit 1; }
    done
    ;;
  *)
    echo "usage: $0 keys|db|compare" >&2
    exit 2
    ;;
esac
