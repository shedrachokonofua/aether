# Caddy for the home gateway: Caddy with the Cloudflare DNS provider (ACME
# DNS-01) and Turmeric's edge module.
#
# Same recipe as ansible/playbooks/home_gateway_stack/caddy/Dockerfile, with
# every input pinned to what the Fedora guest's image was built from on
# 2026-12-01: these base images, Caddy v2.11.9, caddy-dns/cloudflare v0.2.4,
# and Turmeric edge/caddy as of turmeric commit 26a88863 (the build context
# below). The NixOS guest builds it locally (caddy-image.service); it cannot be
# built by Nix because the Turmeric module needs Go >= 1.26.10, newer than
# nixpkgs has.
FROM docker.io/library/caddy@sha256:cda07fe9d82728c7ac44d844306d435e98131423dc7b114f05a8a8ecfff94707 AS builder

COPY turmeric-edge-caddy /src/turmeric-edge-caddy

RUN xcaddy build v2.11.9 \
    --with github.com/caddy-dns/cloudflare@v0.2.4 \
    --with gitlab.home.shdr.ch/so/turmeric/edge/caddy=/src/turmeric-edge-caddy

FROM docker.io/library/caddy@sha256:4851e54a46b206517c574821bb5cc67f170d2156041e9fbc4c9193b45e84a75b

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
