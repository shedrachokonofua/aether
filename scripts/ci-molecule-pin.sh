#!/usr/bin/env bash
set -euo pipefail
pin() {
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]+)\"[[:space:]]*(#.*)?$/\\1/p" tofu/k8s-apps/daimyo.tf
}
tag=$(pin daimyo_molecule_tag)
component=$(pin daimyo_molecule_agent_component)
if ! [[ $tag =~ ^sha256:[0-9a-f]{64}$ && $component =~ ^molecule-agent@sha256:[0-9a-f]{64}$ ]]; then
  echo "Expected one literal Molecule image digest and one component pin" >&2
  exit 1
fi
registry=registry.gitlab.home.shdr.ch
# Public registry. Ignore stale developer credentials and cross-project job tokens.
export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf "$DOCKER_CONFIG"' EXIT
actual=$(crane export --platform linux/amd64 "$registry/so/daimyo/daimyo-molecule@$tag" - |
  tar -xOf - opt/molecule/components/agents/molecule-agent.sha256)
if [[ $actual != "$component" ]]; then
  echo "Molecule image $tag does not contain $component. Update both pins together." >&2
  exit 1
fi
echo "Verified $component in $tag"
