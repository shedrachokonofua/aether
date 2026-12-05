# Metatron 10-package Zeek image for ids-stack and home-gateway tailscale0.
# Built locally by zeek-image.service (same pattern as home-gateway Caddy) so
# container restarts and boots never require outbound network access.
ARG ZEEK_BASE_IMAGE=docker.io/zeek/zeek:9.0.2
FROM ${ZEEK_BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

# Build prerequisites for compiled C++ / Spicy zkg plugins (FoxIO JA4+,
# Corelight XOR-EXE, and Spicy WireGuard/OpenVPN/IPsec analyzers).
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      cmake \
      g++ \
      git \
      libpcap-dev \
      libssl-dev \
      make \
      pkg-config \
      python3 \
      zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

# Configure zkg non-interactively and refresh the official Zeek package index.
RUN zkg autoconfig --force && zkg refresh

# Install the Metatron NDR & fingerprinting suite (Zeek 9.0.2 LTS compatible;
# community-id is built into Zeek via policy/protocols/conn/community-id-logging):
#  1. zeek/foxio/ja4                      - JA4+ (TLS/QUIC/HTTP/SSH/TCP) & JA4D (DHCP)
#  2. zeek/corelight/zeek-long-connections - Persistent C2 / reverse-shell visibility
#  3. zeek-plugins/mdns                   - mDNS IoT discovery & spoofing telemetry
#  4. zeek/corelight/hassh                - SSH client/server HASSH fingerprinting
#  5. zeek/mitre-attack/bzar              - SMB / DCE-RPC MITRE ATT&CK lateral movement
#  6. zeek/corelight/zeek-spicy-wireguard - Unauthorized WireGuard tunnel detection
#  7. zeek/corelight/zeek-spicy-openvpn   - Unauthorized OpenVPN tunnel detection
#  8. zeek/corelight/zeek-xor-exe-plugin  - XOR-obfuscated PE executable detection
#  9. zeek/stratosphereips/zeek-package-ARP - L2 ARP spoofing / gratuitous flood detection
RUN set -eu; \
    install_pkg() { \
      pkg="$1"; \
      echo "=== Installing Zeek package: ${pkg} ==="; \
      zkg install --force --skiptests "${pkg}"; \
    }; \
    install_pkg "zeek/foxio/ja4"; \
    install_pkg "zeek/corelight/zeek-long-connections"; \
    install_pkg "https://github.com/zeek-plugins/mdns"; \
    install_pkg "zeek/corelight/hassh"; \
    install_pkg "zeek/mitre-attack/bzar"; \
    install_pkg "zeek/corelight/zeek-spicy-wireguard"; \
    install_pkg "zeek/corelight/zeek-spicy-openvpn"; \
    install_pkg "zeek/corelight/zeek-xor-exe-plugin"; \
    install_pkg "zeek/stratosphereips/zeek-package-ARP"

# Sanity-check that Zeek parses the installed package set cleanly at build time.
RUN zeek --version && zkg list
