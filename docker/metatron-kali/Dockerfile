# =============================================================================
# Metatron Kali Sandbox Image (SandboxClass: metatron-kali)
# =============================================================================
# Hardened, non-root offensive & posture-assessment container built exclusively
# for throwaway Daimyo Kata microVMs (runtimeClassName: kata-reclaim).
#
# Containment contract:
#   - Host Tetragon is blind inside Kata microVMs. Containment is enforced by:
#       1. Kata hardware virtualization boundary + read-only/ephemeral root
#       2. Non-bypassable Recording Proxy (HTTP_PROXY / HTTPS_PROXY / ALL_PROXY)
#       3. Strict CiliumNetworkPolicy egress allowing ONLY the Recording Proxy
#       4. Zero mounted secrets, zero K8s SA token, uid 10001 non-root execution
#       5. CaMeL Dual-LLM separation (raw target bytes never reach P-LLM)
#   - BANNED TOOLS (never install):
#       * Villager / Cyberspike (hardcoded external exfil telemetry)
#       * Unguarded HexStrike MCP (raw target bytes driving host shell)
#
# Build & digest pin:
#   docker build --platform linux/amd64 -t registry.gitlab.home.shdr.ch/so/metatron/metatron-kali:dev .
#   docker push registry.gitlab.home.shdr.ch/so/metatron/metatron-kali:<sha>
#   # Pass the immutable @sha256:<digest> to Daimyo SandboxClass `metatron-kali`.

# -----------------------------------------------------------------------------
# Stage 1: Go static security utilities (nuclei, ffuf, kdigger, cdk, peirates,
#          cloudfox, chisel, cbomkit-theia)
# -----------------------------------------------------------------------------
FROM golang:1.27.4-bookworm AS go-tools

ARG TARGETARCH=amd64
ENV CGO_ENABLED=0 \
    GOOS=linux \
    GOARCH=${TARGETARCH} \
    GOBIN=/out/bin

RUN mkdir -p /out/bin

RUN go install -v github.com/projectdiscovery/nuclei/v3/cmd/nuclei@v3.11.1 \
 && go install -v github.com/ffuf/ffuf/v2@v2.3.0 \
 && go install -v github.com/quarkslab/kdigger@v1.5.1 \
 && go install -v github.com/cdk-team/CDK/cmd/cdk@v1.5.6 \
 && go install -v github.com/inguardians/peirates@v1.1.35 \
 && go install -v github.com/BishopFox/cloudfox@v2.0.5 \
 && go install -v github.com/jpillora/chisel@v1.12.0 \
 && go install -v github.com/PQCA/cbomkit-theia@v1.1.2

# -----------------------------------------------------------------------------
# Stage 2: Rust static security utilities (legba)
# -----------------------------------------------------------------------------
FROM rust:1.100.1-bookworm AS rust-tools

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      pkg-config \
      libssl-dev \
      libsmbclient-dev \
      libclang-dev \
      cmake \
 && rm -rf /var/lib/apt/lists/* \
 && cargo install --locked --root /out legba --version 1.3.0

# -----------------------------------------------------------------------------
# Stage 3: Final hardened non-root Kali runtime for Kata microVM
# -----------------------------------------------------------------------------
# Pin to an immutable digest via CI (mirrors daimyo.tf digest discipline).
FROM kalilinux/kali-rolling:latest

LABEL org.opencontainers.image.title="metatron-kali" \
      org.opencontainers.image.description="Non-root hardened Kali offensive & posture-assessment sandbox for Daimyo Kata microVMs" \
      org.opencontainers.image.source="https://gitlab.home.shdr.ch/so/aether/aether" \
      org.opencontainers.image.vendor="aether" \
      io.aether.metatron.sandbox-class="metatron-kali" \
      io.aether.metatron.containment="kata+cilium+recording-proxy"

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_BREAK_SYSTEM_PACKAGES=1 \
    PLAYWRIGHT_BROWSERS_PATH=/opt/playwright \
    # Mandatory non-bypassable Metatron Recording Proxy wiring.
    # CiliumNetworkPolicy in `metatron-tasks` drops all direct egress that
    # bypasses this Service endpoint.
    HTTP_PROXY=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    HTTPS_PROXY=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    ALL_PROXY=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    http_proxy=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    https_proxy=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    all_proxy=http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080 \
    NO_PROXY=localhost,127.0.0.1 \
    no_proxy=localhost,127.0.0.1 \
    # Recording Proxy inspection CA (mounted read-only at runtime; zero private keys).
    SSL_CERT_FILE=/etc/metatron/proxy-ca/ca.crt \
    REQUESTS_CA_BUNDLE=/etc/metatron/proxy-ca/ca.crt \
    NODE_EXTRA_CA_CERTS=/etc/metatron/proxy-ca/ca.crt \
    # Suppress third-party telemetry & unsolicited update checks.
    NUCLEI_DISABLE_UPDATE_CHECK=true \
    PROWLER_TELEMETRY=false \
    DO_NOT_TRACK=1 \
    DISABLE_TELEMETRY=1 \
    MSF_DATABASE_CONFIG=""

# Install curated Kali offensive, protocol, TLS/SSH PQC, and cloud audit suite.
# Explicitly excludes Villager and HexStrike MCP.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      dnsutils \
      git \
      jq \
      ripgrep \
      python3 \
      python3-pip \
      python3-venv \
      python3-impacket \
      python3-pwntools \
      impacket-scripts \
      nmap \
      sqlmap \
      netexec \
      metasploit-framework \
      bettercap \
      responder \
      mitm6 \
      ssh-audit \
      testssl.sh \
      hurl \
      # Chromium / Playwright system runtime libraries
      libnss3 \
      libnspr4 \
      libatk1.0-0 \
      libatk-bridge2.0-0 \
      libcups2 \
      libdrm2 \
      libxkbcommon0 \
      libxcomposite1 \
      libxdamage1 \
      libxfixes3 \
      libxrandr2 \
      libgbm1 \
      libasound2t64 \
      libpango-1.0-0 \
      libcairo2 \
      fonts-liberation \
 && rm -rf /var/lib/apt/lists/* \
 && apt-get clean

# Copy static Go & Rust tools from builder stages.
COPY --from=go-tools /out/bin/* /usr/local/bin/
COPY --from=rust-tools /out/bin/legba /usr/local/bin/legba

# Provide `cbomkit` symlink for PQCA cbomkit-theia CLI ergonomics.
RUN ln -sf /usr/local/bin/cbomkit-theia /usr/local/bin/cbomkit

# Install Playwright (Python + Chromium) and Prowler into an isolated venv
# (unset proxy during image build so build-time package fetches use CI egress,
# while runtime ENV remains locked to the Recording Proxy).
RUN env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
      python3 -m venv /opt/metatron-venv \
 && env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
      /opt/metatron-venv/bin/pip install --no-cache-dir \
        "playwright>=1.50,<2.0" \
        "prowler>=5.0,<6.0" \
 && mkdir -p /opt/playwright \
 && env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
      /opt/metatron-venv/bin/playwright install chromium \
 && ln -sf /opt/metatron-venv/bin/playwright /usr/local/bin/playwright \
 && ln -sf /opt/metatron-venv/bin/prowler /usr/local/bin/prowler \
 && chmod -R a+rX /opt/metatron-venv /opt/playwright

# Create unprivileged user (uid/gid 10001 — matches Daimyo Kata sandbox convention),
# strip SUID/SGID bits, and scrub any default credential/cache directories.
RUN groupadd --gid 10001 metatron \
 && useradd --uid 10001 --gid 10001 --home-dir /home/metatron --create-home --shell /bin/bash metatron \
 && mkdir -p /workspace /etc/metatron/proxy-ca /home/metatron/.config/nuclei /tmp/metatron \
 && chown -R 10001:10001 /workspace /home/metatron /tmp/metatron \
 && chmod 0755 /etc/metatron /etc/metatron/proxy-ca \
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} + 2>/dev/null || true \
 && rm -rf \
      /root/.ssh /root/.aws /root/.kube /root/.msf4 /root/.netrc \
      /home/metatron/.ssh /home/metatron/.aws /home/metatron/.kube /home/metatron/.netrc \
      /tmp/* /var/tmp/*

# Copy fail-closed sandbox entrypoint verifier.
RUN cat <<'EOF' > /usr/local/bin/metatron-sandbox-entrypoint
#!/usr/bin/env bash
set -euo pipefail

# 1. Enforce non-root execution.
if [[ "$(id -u)" -eq 0 ]]; then
  echo "FATAL: metatron-kali refuses to run as root (uid 0)." >&2
  exit 77
fi

# 2. Enforce zero mounted Kubernetes ServiceAccount tokens.
if [[ -e /var/run/secrets/kubernetes.io/serviceaccount/token ]]; then
  echo "FATAL: Kubernetes ServiceAccount token detected inside metatron-kali sandbox." >&2
  exit 78
fi

# 3. Enforce Recording Proxy environment wiring.
if [[ -z "${HTTP_PROXY:-}" || -z "${HTTPS_PROXY:-}" ]]; then
  echo "FATAL: HTTP_PROXY and HTTPS_PROXY must point to Metatron Recording Proxy." >&2
  exit 79
fi

if [[ "${1:-}" == "--check" ]]; then
  cat <<JSON
{"status":"ok","uid":$(id -u),"gid":$(id -g),"http_proxy":"${HTTP_PROXY}","https_proxy":"${HTTPS_PROXY}","sa_token_present":false}
JSON
  exit 0
fi

exec "$@"
EOF
RUN chmod 0755 /usr/local/bin/metatron-sandbox-entrypoint

ENV PATH="/opt/metatron-venv/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HOME=/home/metatron

WORKDIR /workspace
USER 10001:10001

ENTRYPOINT ["/usr/local/bin/metatron-sandbox-entrypoint"]
CMD ["sleep", "infinity"]
