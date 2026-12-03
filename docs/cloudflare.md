# Cloudflare

## Domain

The root domain `shdr.ch` (derived from "Shedrach" without vowels) is managed through Cloudflare with full DNS management.

## Zone Configuration

The zone is configured with the following settings:

- **SSL Mode**: Strict - Requires valid SSL certificates on origin servers
- **Always Use HTTPS**: Enabled - Forces HTTPS for all requests
- **Zone Type**: Full - Complete DNS management through Cloudflare

## DNS Management

### Public Gateway

The domain routes public traffic through the AWS-hosted public gateway with Cloudflare's CDN and DDoS protection enabled.

| Record Type | Name | Target                | Proxied | Purpose                                                                             |
| ----------- | ---- | --------------------- | ------- | ----------------------------------------------------------------------------------- |
| A           | @    | AWS Public Gateway IP | Yes     | Root domain routing                                                                 |
| A           | \*   | AWS Public Gateway IP | Yes     | Wildcard subdomain routing                                                          |
| A           | tv   | AWS Public Gateway IP | No      | Jellyfin video streaming (unproxied to comply with Cloudflare ToS on video content) |
| A           | nextcloud | AWS Public Gateway IP | No      | Nextcloud file sync and large uploads through the public gateway                     |

### Additional zones

| Zone | Account | Records | Notes |
| ---- | ------- | ------- | ----- |
| `seven30.xyz` | Seven30 (provider alias `cloudflare.seven30`) | `@`, `*` → public gateway, proxied | Studio tenant; see `tofu/home/kubernetes/vcluster.tf` |
| `attain.ing` | Aether (default provider) | `@`, `*` → public gateway, proxied | Attaining studio. Zone created by Cloudflare Registrar and adopted via an `import` block in `tofu/cloudflare.tf`. `arpa.attain.ing` and below are private: resolved only by LAN/admin split DNS and 404'd on the home gateway's public listener. `.ing` is HSTS-preloaded, so HTTPS is mandatory on every host. |

### Email (ProtonMail)

The domain is configured for ProtonMail email service, providing end-to-end encrypted email with custom domain support. This includes all necessary DNS records for email authentication (SPF, DKIM, DMARC) and proper mail routing.

| Record Type | Name                    | Priority | Purpose                              |
| ----------- | ----------------------- | -------- | ------------------------------------ |
| MX          | shdr.ch                 | 10       | Primary mail server                  |
| MX          | shdr.ch                 | 20       | Secondary mail server                |
| CNAME       | protonmail.\_domainkey  | -        | DKIM verification 1                  |
| CNAME       | protonmail2.\_domainkey | -        | DKIM verification 2                  |
| CNAME       | protonmail3.\_domainkey | -        | DKIM verification 3                  |
| TXT         | \_dmarc                 | -        | DMARC policy (reports to Cloudflare) |
| TXT         | shdr.ch                 | -        | SPF record                           |
| TXT         | shdr.ch                 | -        | Domain verification                  |

### Email (AWS SES)

DNS records for AWS SES domain verification and DKIM authentication, enabling outbound email from the home network.

| Record Type | Name                  | Purpose                 |
| ----------- | --------------------- | ----------------------- |
| CNAME       | \<token\>.\_domainkey | DKIM verification 1     |
| CNAME       | \<token\>.\_domainkey | DKIM verification 2     |
| CNAME       | \<token\>.\_domainkey | DKIM verification 3     |
| TXT         | \_amazonses           | SES domain verification |

The SPF record includes `amazonses.com` to authorize SES as a sender.

### ACME DNS Validation

Caddy uses Cloudflare's DNS API to perform ACME DNS validation for `*.home.shdr.ch` subdomains. This allows automatic SSL certificate provisioning without requiring explicit DNS records in Cloudflare for each internal service.

## Audit collection (vigil)

Account audit logs are collected by **vigil** (`cloudflare.audit`, about every
six minutes). It uses its own token, `aether-cloud-audit`: Access: Audit Logs
Read and Account Settings Read on one account, created by OpenTofu in
`tofu/cloudflare_cloud_audit.tf` and read from Bao at runtime (Cloudflare has
no federation — one of the two irreducibly static credentials, PLAN.md
inventory). vigil reads the token again on every poll, so a replaced token is
picked up without a restart. The full token layout is in
[secrets.md](secrets.md#cloudflare-api-tokens).
