#!/usr/bin/env bash
set -euo pipefail

artifact=config/daimyo-molecule-artifact.json
expected_repo=registry.gitlab.home.shdr.ch/so/daimyo/daimyo-molecule

if [[ ! -f $artifact ]]; then
  echo "Missing Molecule artifact manifest: $artifact" >&2
  exit 1
fi

jq -e --arg repo "$expected_repo" '
  type == "object" and
  (.schema_version | type == "number") and
  .schema_version == 1 and
  .platform == "linux/amd64" and
  .repository == $repo and
  (.image_digest | type == "string" and test("^sha256:[0-9a-f]{64}$")) and
  .image == (.repository + "@" + .image_digest) and
  (.agent_component | type == "string" and test("^molecule-agent@sha256:[0-9a-f]{64}$")) and
  (.source_sha | type == "string" and test("^[0-9a-f]{40}$")) and
  (.molecule_rev | type == "string" and test("^[0-9a-f]{40}$"))
' "$artifact" >/dev/null || {
  echo "Invalid Molecule artifact manifest: $artifact" >&2
  exit 1
}

platform=$(jq -r '.platform' "$artifact")
image=$(jq -r '.image' "$artifact")
tag=$(jq -r '.image_digest' "$artifact")
component=$(jq -r '.agent_component' "$artifact")

# Public registry. Ignore stale developer credentials and cross-project job tokens.
export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf "$DOCKER_CONFIG"' EXIT

actual_digest=$(crane digest --platform "$platform" "$image")
if [[ $actual_digest != "$tag" ]]; then
  echo "Molecule image $image resolved to digest $actual_digest (expected $tag)" >&2
  exit 1
fi

actual_component=$(crane export --platform "$platform" "$image" - |
  tar -xOf - opt/molecule/components/agents/molecule-agent.sha256)
if [[ $actual_component != "$component" ]]; then
  echo "Molecule image $tag does not contain $component (got ${actual_component:-<empty>}). Update $artifact." >&2
  exit 1
fi

echo "Verified $component in $tag"
