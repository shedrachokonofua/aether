#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
mode=${1:-run}
[[ $mode == preflight || $mode == run ]] || exit 2
pin=$(sed -n 's/^  metatron_image_digest  *= "\(sha256:[a-f0-9]*\)".*/\1/p' tofu/k8s-apps/metatron_release.tf)
[[ $pin =~ ^sha256:[a-f0-9]{64}$ && $(kubectl config current-context) == admin@aether-k8s ]] || { echo "Expected the reviewed Metatron digest and admin@aether-k8s context" >&2; exit 1; }
kubectl -n metatron get pods -o json | jq -e --arg pin "$pin" '
  [.items[] | select(.metadata.deletionTimestamp == null) | .status.containerStatuses[]?
    | select(.image | contains("/so/metatron@"))] |
    length > 0 and all(.ready and (.image | endswith($pin)))' >/dev/null || {
  echo 'Metatron reader is missing, stale or not ready' >&2; exit 1;
}
host=$(yq '.monitoring_stack.ip' config/vm.yml)
path=nix/hosts/monitoring-stack
sha=$(cat clickhouse/zeek-ipv6/*.py clickhouse/zeek-ipv6/*.sql "$path"/clickhouse-{zeek-ipv6,goose}.sh | sha256sum | cut -d' ' -f1)
exec ssh "root@$host" /run/current-system/sw/bin/zeek-ipv6 "$mode" "$sha" "$pin"
