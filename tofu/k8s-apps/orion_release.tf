# Orion chart release: pins chart `0.1.0-g<sha>` (Deployment shape, Agents,
# prompts, grants, orion-skills). The app image is NOT pinned here: it runs
# main:latest and Keel rolls each new digest. Bump this SHA when a main commit
# changes the chart; see docs/orion.md.
locals {
  orion_release = "8fa0023d6caf6d351dcce0e6f44b4254a4b3d093"
}
