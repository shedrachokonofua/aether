# `morpheus` — Stateless OCI Outside-In Vantage

Stateless hardened NixOS (`aarch64-linux`) outside-in security vantage running on
Oracle Cloud Infrastructure (`ca-toronto-1`) alongside `rama` (`aether-oci-a1`),
leaving `rama` 100% untouched.

- **Placement & cloud IaC:** [`tofu/oci/morpheus.tf`](../../../tofu/oci/morpheus.tf)
- **Flake output:** `.#nixosConfigurations.morpheus` (`aarch64-linux`)
- **OCI Free-Tier math:** API-verified `$0 CAD` for 4 OCPUs / 24 GB RAM on active
  PAYG subscription `77150195` (`rama` 2/12 + `morpheus` 1/6 default, upgradeable
  to 2/12).

## Trust Boundary & Hardening

1. **Zero inbound network exposure:**
   - Dedicated isolated VCN (`10.20.1.0/24` + Oracle `/56` IPv6) completely
     separate from `rama`'s VCN (`10.20.0.0/24`).
   - Dedicated 0-inbound OCI security list (zero TCP/UDP/ICMP ingress rules for
     both IPv4 and IPv6).
   - Host `nftables` firewall drops all unsolicited inbound traffic (`allowPing = false`).
   - No `sshd`, no WireGuard, no Tailscale, no `step-ca`, no OpenBao agent, and
     zero home credentials.
2. **OCI Instance Principal bucket split:**
   - Dynamic Resource Group `metatron-morpheus` is pinned strictly to `morpheus`'s
     instance OCID.
   - `metatron-morpheus-in`: read-only (signed scan & upgrade manifests).
   - `metatron-morpheus-out`: `OBJECT_CREATE` write-only (`--no-overwrite`,
     versioned, 14-day lifecycle expiry). Even full compromise of `morpheus`
     cannot read past results, overwrite evidence, or delete prior runs.
3. **Post-quantum cryptography only (zero classical ES256/RS256):**
   - Scan manifests (`manifest/hourly.json`, `manifest/daily.json`) and nightly
     upgrade descriptors (`upgrade/current.json`) MUST carry a detached FIPS 204
     `ML-DSA-87` or `ML-DSA-65` signature verified against pinned public keys at
     `/etc/metatron/manifest-verify-mldsa.pub` and
     `/etc/metatron/upgrade-verify-mldsa.pub`.
   - Short-lived L7 auth tokens presented to `link` via `X-Metatron-Auth` are
     strictly restricted to `blake3-mac-256`, `ml-dsa-65`, or `ml-dsa-87`
     (`<= 10m` TTL). Classical `ES256`/`RS256` tokens are rejected on both
     `morpheus` and `link`.

## Scheduled Units

| Unit | Cadence | Responsibility |
| --- | --- | --- |
| `metatron-invariants.timer` | Every 15m | Runs `invariants.hurl` ("closed means closed" + auth gates + HTTPS redirects + public health) and uploads JSON results. |
| `metatron-vantage-hourly.timer` | Hourly | Pulls signed hourly manifest; runs IPv4+IPv6 `nmap`, `metatron-pq-probe` (TLS `X25519MLKEM768`/`MLKEM1024`, SSH `mlkem768x25519-sha256`, OIDC JWKS), `dnsx`/`baddns`/SPF/DMARC, and unexempt CrowdSec canary probe. |
| `metatron-vantage-daily.timer` | 03:15 UTC | Pulls signed daily manifest; runs daily signed `nuclei` + read-only `prowler` (OCI + Cloudflare). |
| `metatron-self-upgrade.timer` | 04:30 UTC | Pulls signed upgrade descriptor; tests new NixOS generation with 3 canary checks (0-inbound listeners, IMDSv2, `invariants.hurl`), promoting with `nixos-rebuild boot` on pass or rolling back immediately on failure. |

## Verification (Offline)

```bash
nix develop --command bash -c 'nix-instantiate --parse nix/hosts/morpheus/default.nix > /dev/null'
nix develop --command bash -c 'nix-instantiate --parse flake.nix > /dev/null'
```
