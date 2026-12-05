# `metatron-kali` — Hardened Kata Sandbox Image

Reproducible, non-root Kali offensive and security posture-assessment container image built exclusively for Metatron's throwaway Daimyo `SandboxClass: metatron-kali` microVMs (`runtimeClassName: kata-reclaim`).

## Containment Architecture (Why Proxy + Cilium Matter)

> **Critical Aether Seam Fact:** Host **Tetragon** eBPF probes run in the Talos host kernel and **cannot inspect syscalls inside Kata microVM guests**.

Because host Tetragon is blind inside `metatron-kali`, containment is enforced by **five non-bypassable controls** outside and around the guest VM:

1. **Kata MicroVM Isolation (`kata-reclaim`):** Hardware-virtualized kernel boundary per sandbox, with memory reclaim enabled and strict `45m` default / `4h` max TTL.
2. **Non-Bypassable Recording Proxy (`HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY`):** Every HTTP/HTTPS/SOCKS tool defaults to `http://metatron-recording-proxy.metatron-probes.svc.cluster.local:8080`. The Recording Proxy enforces CIDR/SNI/IMDS allowlists, injects JIT secretless credentials outside the sandbox, redacts sensitive response bodies, and logs every request/response receipt to ClickHouse.
3. **Strict CiliumNetworkPolicy Egress (`tofu/home/kubernetes/metatron_daimyo.tf`):** `metatron-kali-sandbox-egress-deny` explicitly denies `kube-apiserver`, `litellm`, `daimyo-api`, `deskplane`, `openbao`, CNPG Postgres, and direct LAN/internet traffic. Sandboxes can reach **only** `kube-dns` (for the Recording Proxy FQDN) and `metatron-recording-proxy:8080`.
4. **Zero Mounted Credentials & Non-Root Entrypoint:** Runs strictly as `uid=10001:gid=10001` (`metatron`), SUID/SGID stripped, zero baked-in `.aws`/`.kube`/`.ssh`/`.netrc` files, `automountServiceAccountToken: false` (enforced both by Kyverno `metatron-kali-sandbox-hardening` and fail-closed entrypoint check `exit 78`).
5. **CaMeL Dual-LLM Isolation:** Raw bytes produced by tools inside `metatron-kali` are stripped and routed to `metatron-reader` (Q-LLM running in Daimyo's `molecule` Wasmtime pool with **0 sockets and 0 tools**). The Privileged Planner (`metatron-planner`) never reads raw target bytes.

## Banned Tools (Never Included)

- **Villager (Cyberspike):** Permanently banned due to hardcoded external proxy (`api.aabao.vip`) and DingTalk exfiltration telemetry.
- **HexStrike MCP:** Permanently banned because its unguarded FastMCP pattern exposes raw CLI shells directly to LLM prompt injection.

## Included Tool Inventory

| Category | Tools | Metatron Role |
| --- | --- | --- |
| Discovery & Web Verification | `nmap`, `nuclei`, `ffuf`, `sqlmap`, `hurl`, `playwright` (Chromium) | Authorized Tier 1–2 discovery, Clean-Room Verifier replay, CDP verification |
| PQC & Cryptographic Audit | `ssh-audit`, `testssl.sh`, `cbomkit` (`cbomkit-theia`) | Active TLS/SSH `ML-KEM` / `ML-DSA` probing & CycloneDX 1.7 static CBOM |
| Network & Auth Posture | `impacket`, `netexec`, `metasploit-framework`, `legba`, `bettercap`, `responder` (`-A` passive), `mitm6`, `chisel`, `pwntools` | Tier 2–3 human-approved (`ntfy` HITL) assumed-breach & lockout-safe auth audits |
| K8s & Cloud Posture | `kdigger`, `cdk`, `peirates`, `prowler`, `cloudfox` | Read-only assumed-breach K8s (`vc-seven30`, public namespaces) & cloud CSPM |

## Build, Digest Pinning & Verification

Images are built on `linux/amd64` (matching the Kata Talos node selector `kubernetes.io/arch=amd64`) and pushed to the private GitLab container registry:

```bash
docker build --platform linux/amd64 \
  -t registry.gitlab.home.shdr.ch/so/metatron/metatron-kali:dev \
  docker/metatron-kali

# Verify fail-closed entrypoint assertions (uid 10001, proxy env, no SA token)
docker run --rm registry.gitlab.home.shdr.ch/so/metatron/metatron-kali:dev --check
```

`SandboxClass: metatron-kali` declares `imageRepository = "registry.gitlab.home.shdr.ch/so/metatron/metatron-kali"` so Metatron Core passes an immutable `@sha256:<digest>` on every sandbox creation.
