# shellcheck shell=bash
# Both entry points use this lock scope. Only Nix sets production paths.
set -euo pipefail
umask 077
: "${bundle:?}" "${sourceDir:?}" "${runner:?}" "${gooseHelper:?}" "${pin:?}"
[[ $# == 3 && ( $1 == run || $1 == preflight ) ]] || exit 2
export LC_ALL=C
ARTIFACT=$(cat "$sourceDir"/*.py "$sourceDir"/*.sql "$runner" "$gooseHelper" | sha256sum | cut -d' ' -f1)
export ARTIFACT
[[ $2 == "$ARTIFACT" && $3 == "$pin" ]] || { echo '001_ipv6_addresses: stale command or reader' >&2; exit 1; }
export METATRON_PIN="$pin"
if [[ ${production:-} == yes ]]; then
  unset KILL_AT ZEEK_IPV6_TEST_CLICKHOUSE_DISPOSABLE
  export JOURNAL=yes
  # Nix sets hostRoot empty. Only the guard rehearsal points it at a temp tree.
  : "${hostRoot?}"
  exec 9>>"$hostRoot/run/lock/yuba-nixos.lock" 7>>"$hostRoot/run/nixos/switch-to-configuration.lock"
  if ! flock -nx 9 || ! flock -nx 7; then echo 'Activation in progress' >&2; exit 1; fi
  # A deploy activates and promotes a generation without a reboot, so the
  # booted system may be older. The locks above exclude a running activation.
  [[ $hostRoot/run/current-system -ef $hostRoot/nix/var/nix/profiles/system &&
     $0 -ef $hostRoot/run/current-system/sw/bin/zeek-ipv6 ]] || { echo 'Stale generation' >&2; exit 1; }
  client=(podman exec -i clickhouse clickhouse-client --user aether)
else
  [[ ${ZEEK_IPV6_TEST_CLICKHOUSE_DISPOSABLE:-} == 1 ]] || { echo 'Disposable ClickHouse required' >&2; exit 1; }
  export CLICKHOUSE_PASSWORD=fixture
  client=(clickhouse client --host=127.0.0.1 --port="${port:?}" --user=aether)
  [[ $("${client[@]}" -q "SELECT path FROM system.disks WHERE name='default'") == "${dataRoot:?}/data/" ]]
fi
ch() { "${client[@]}" "$@"; }
# Source the fixed helper to retain its data-root flock on fd 8 through exit.
# The mode travels as $2 so the sample gate can separate a resume from a
# preflight, which writes nothing.
# shellcheck disable=SC1090
source "$gooseHelper" zeek-verify "$1"
python3 -B "$sourceDir/migrate.py" "$1" "${client[@]}"
