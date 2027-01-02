# Orion chart release: pins chart `0.1.0-g<sha>` (Deployment shape, Agents,
# prompts, grants, orion-skills). The app image is NOT pinned here: it runs
# main:latest and Keel rolls each new digest. Bump this SHA when a main commit
# changes the chart; see docs/orion.md.
locals {
  orion_release = "6e74979e908840d94443907a018d87fc1c89731c"
}
