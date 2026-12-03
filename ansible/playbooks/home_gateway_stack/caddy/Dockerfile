FROM docker.io/library/caddy:builder AS builder

COPY turmeric-edge-caddy /src/turmeric-edge-caddy

RUN xcaddy build \
    --with github.com/caddy-dns/cloudflare \
    --with gitlab.home.shdr.ch/so/turmeric/edge/caddy=/src/turmeric-edge-caddy

FROM docker.io/library/caddy:latest

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
