#!/usr/bin/env bash
# Exercise the actual helper hook under Runner's strict shell options.
set -euo pipefail
template=tofu/k8s-platform/gitlab_runner.values.yaml.tftpl
hook=$(yq -r '.runners.config' "$template" | yq -p toml -er '.runners[0].pre_get_sources_script')
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
cd "$sandbox"
printf '%s\n' "$hook" | sed 's|/ci|./ci|g' > hook.sh

# Model disk usage before and after deleting the oldest archive.
df() {
  local used=$before
  if [[ ! -e ci/cache/old/cache.zip ]]; then used=$after; fi
  if [[ $used == unavailable ]]; then return 1; fi
  printf 'Filesystem Blocks Used Available Capacity Mounted\ndisk 100 0 0 %s%% /ci\n' "$used"
}

check() {
  local before=$1 after=$2 expected=$3
  echo "CI disk $before -> $after, expect $expected cached archives"
  mkdir -p ci/cache/{old,new}
  touch ci/cache/{old,new}/cache.zip
  touch -m -d '1 hour ago' ci/cache/old/cache.zip
  # shellcheck disable=SC1091
  source ./hook.sh
  [[ -d ci/tmp && -d ci/cache ]]
  [[ $(find ci/cache -name cache.zip | wc -l) -eq $expected ]]
  if (( expected == 1 )); then [[ -f ci/cache/new/cache.zip ]]; fi
}

check 74 74 2
check 75 60 1
check 76 70 0
check unavailable unavailable 2
check 80 unavailable 1

# Required setup must still fail if the mount cannot hold directories.
mkdir broken
touch broken/ci
if (cd broken && bash -eo pipefail ../hook.sh 2>/dev/null); then
  echo "Runner continued without its CI directories" >&2
  exit 1
fi
