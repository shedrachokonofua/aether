# =============================================================================
# Cloudflare — cloud-audit (vigil) API token
# =============================================================================
# Read-only, one account: the account permissions for cloudflare.audit plus
# zone-scoped Analytics Read + Zone Read on shdr.ch and attain.ing for
# cloudflare.waf (seven30.* live in a separate Cloudflare account).
# One of the two irreducibly static credentials in the vigil design
# (Cloudflare has no federation — PLAN.md credential inventory). The value
# flows to Bao via the home module (openbao_cloud_audit.tf).
#
# History: the token tofu uses for zones cannot manage API tokens (403 9109
# on plan, 2026-07-18), so from 2026-07-25 vigil shared that token. Since
# 2026-12-03 the token_admin provider alias creates this one instead.
#
# To replace it: tofu apply -replace=cloudflare_api_token.cloud_audit, then
# apply module.home.vault_kv_secret_v2.cloud_audit so Bao gets the new value.

resource "cloudflare_api_token" "cloud_audit" {
  provider = cloudflare.token_admin
  name     = "aether-cloud-audit"

  policies = [
    {
      effect = "allow"
      permission_groups = [
        { id = "b05b28e839c54467a7d6cba5d3abb5a3" }, # Access: Audit Logs Read
        { id = "c1fde68c7bcc44588cbb6ddbc16d6480" }, # Account Settings Read
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.${local.cloudflare.account_id}" = "*"
      })
    },
    {
      effect = "allow"
      permission_groups = [
        { id = "9c88f9c5bce24ce7af9a958ba9c504db" },    # Analytics Read (cloudflare.waf GraphQL)
        { id = local.cloudflare_permission_zone_read }, # Zone Read (c8fed203ed3043cba015a93ad1616f1f)
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.zone.${cloudflare_zone.shdrch_domain.id}"    = "*"
        "com.cloudflare.api.account.zone.${cloudflare_zone.attaining_domain.id}" = "*"
      })
    },
  ]
}
