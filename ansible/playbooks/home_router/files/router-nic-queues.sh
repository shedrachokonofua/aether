#!/bin/bash
# Give the router VM one virtio queue pair per vCPU, restart it, and roll back
# if it does not come back. Runs detached on the Proxmox node (systemd-run),
# because the operator's own connection goes through the router being restarted.
# Usage: router-nic-queues.sh <vmid> <queues> <router-ip> <host:port behind the router>
# Healthy = the router's SSH answers and a TCP service behind it is reachable
# (proves forwarding). The router drops ICMP from this side, so no ping.
set -u
VM=$1 Q=$2 IP=$3 BEHIND=$4
exec >>/var/log/router-nic-queues.log 2>&1
log() { echo "$(date -Is) $*"; }

declare -A orig
changed=0
for n in 0 1 2; do
  cur=$(qm config "$VM" | sed -n "s/^net$n: //p")
  [ -n "$cur" ] || continue
  orig[$n]=$cur
  want=$(echo "$cur" | sed -E 's/,queues=[0-9]+//')",queues=$Q"
  if [ "$cur" != "$want" ]; then qm set "$VM" --net$n "$want"; changed=1; fi
done
[ "$changed" = 1 ] || { log "already at queues=$Q; nothing to do"; exit 0; }
log "set queues=$Q; restarting $VM"

restart() { qm shutdown "$VM" --timeout 90 || qm stop "$VM"; qm start "$VM"; }
healthy() {
  for _ in $(seq 1 48); do   # up to 4 minutes
    sleep 5
    timeout 3 bash -c "</dev/tcp/$IP/22" 2>/dev/null &&
      timeout 3 bash -c "</dev/tcp/${BEHIND%:*}/${BEHIND#*:}" 2>/dev/null && return 0
  done
  return 1
}

restart
if healthy; then log "router back up with queues=$Q"; exit 0; fi

log "router not healthy after 4 minutes; rolling back"
for n in "${!orig[@]}"; do qm set "$VM" --net$n "${orig[$n]}"; done
qm stop "$VM"; qm start "$VM"
healthy && log "rolled back; router up" || log "ROLLBACK DID NOT RECOVER; router still down"
