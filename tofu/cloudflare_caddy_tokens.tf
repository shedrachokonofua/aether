# =============================================================================
# Cloudflare — one DNS-01 token per Caddy
# =============================================================================
# Each Caddy needs to prove control of a name by writing a TXT record, and
# nothing more. So each gateway gets its own token that can read the three
# zones Caddy serves (shdr.ch, attain.ing, seven30.xyz) and edit their DNS
# records. A zone missing here is not noticed until a certificate for it comes
# up for renewal, so add the zone here when a gateway starts serving a new one. The token tofu itself uses
# for zones, settings and the tunnel stays in the secrets file.
#
# They are created with the token_admin provider alias, whose own token can
# only manage tokens.
#
# To replace one: tofu apply -replace=cloudflare_api_token.caddy_public (or
# caddy_home), then `task tofu:write-outputs` and run the gateway's Caddy
# playbook.

locals {
  # Permission group ids are the same for every Cloudflare account. Read from
  # GET /user/tokens/permission_groups on 2026-12-03.
  cloudflare_permission_dns_write = "4755a26eedb94da69e1066d98aa820be"
  cloudflare_permission_zone_read = "c8fed203ed3043cba015a93ad1616f1f"

  cloudflare_caddy_token_policies = [{
    effect = "allow"
    permission_groups = [
      { id = local.cloudflare_permission_dns_write },
      { id = local.cloudflare_permission_zone_read },
    ]
    resources = jsonencode({
      "com.cloudflare.api.account.zone.${cloudflare_zone.shdrch_domain.id}"    = "*"
      "com.cloudflare.api.account.zone.${cloudflare_zone.attaining_domain.id}" = "*"
      "com.cloudflare.api.account.zone.${cloudflare_zone.seven30_domain.id}"   = "*"
    })
  }]
}

resource "cloudflare_api_token" "caddy_home" {
  provider = cloudflare.token_admin
  name     = "aether-caddy-home"
  policies = local.cloudflare_caddy_token_policies
}

resource "cloudflare_api_token" "caddy_public" {
  provider = cloudflare.token_admin
  name     = "aether-caddy-public"
  policies = local.cloudflare_caddy_token_policies
}
