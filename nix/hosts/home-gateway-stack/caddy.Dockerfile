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
FROM docker.io/library/caddy:2.11.9-builder@sha256:8e55b867a920d1aa86d7889e73a4e06740443d6d8d7c85580f648af860c6169c AS builder

COPY turmeric-edge-caddy /src/turmeric-edge-caddy

RUN xcaddy build v2.11.9 \
    --with github.com/caddy-dns/cloudflare@v0.2.4 \
    --with gitlab.home.shdr.ch/so/turmeric/edge/caddy=/src/turmeric-edge-caddy

FROM docker.io/library/caddy:2.11.9@sha256:ba5419d52b77fc3e52d78418342ed27f009d9d36dbae790d12a5dfbbde1b4ab7

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
