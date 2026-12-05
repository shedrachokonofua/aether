#!/bin/bash
# Build custom Caddy binary with CrowdSec and Cloudflare plugins
# Run this locally before deploying: ./build-caddy.sh
#
# Minimum Caddy version: v2.11.2 (CVE-2026-30851 forward_auth copy_headers fix).

set -euo pipefail

MIN_CADDY_VERSION="2.11.2"
CADDY_VERSION="${CADDY_VERSION:-v2.11.9}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ "$CADDY_VERSION" != "latest" ]]; then
  ver_clean="${CADDY_VERSION#v}"
  if [[ "$(printf '%s\n%s\n' "$MIN_CADDY_VERSION" "$ver_clean" | sort -V | head -n1)" != "$MIN_CADDY_VERSION" ]]; then
    echo "ERROR: CADDY_VERSION=$CADDY_VERSION is below minimum $MIN_CADDY_VERSION (CVE-2026-30851)" >&2
    exit 1
  fi
fi

echo "Building Caddy ${CADDY_VERSION} with plugins..."
echo "Output directory: $SCRIPT_DIR"

# Run builder image natively (host arch); cross-compile to linux/amd64.
# Avoids qemu user-mode emulation bugs (SIGSEGV in go runtime) on Apple Silicon.
docker run --rm \
  -e GOOS=linux -e GOARCH=amd64 -e CGO_ENABLED=0 \
  -v "${SCRIPT_DIR}:/output" \
  caddy:builder \
  xcaddy build "$CADDY_VERSION" \
    --with github.com/caddy-dns/cloudflare \
    --with github.com/WeidiDeng/caddy-cloudflare-ip \
    --with github.com/hslatman/caddy-crowdsec-bouncer/http \
    --with github.com/hslatman/caddy-crowdsec-bouncer/appsec \
    --output /output/aether-link-caddy

echo "Built: $SCRIPT_DIR/aether-link-caddy"
echo "Size: $(du -h "$SCRIPT_DIR/aether-link-caddy" | cut -f1)"

