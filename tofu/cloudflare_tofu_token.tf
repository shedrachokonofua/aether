# =============================================================================
# Cloudflare — the token tofu itself uses
# =============================================================================
# The default cloudflare provider (and the seven30 alias) manage zones, DNS
# records, zone settings, rulesets and the tunnel with this token. It is
# created here by the token_admin provider alias, and its value is copied
# into the secrets file as cloudflare.dns_api_key, which is where the
# providers read it. Reading it from the secrets file rather than from this
# resource keeps every plan working while the token is being replaced.
#
# The permissions are the ones the hand-made token it replaced had (read
# from the API on 2026-12-03). Permission group ids are the same for every
# Cloudflare account.
#
# To replace it:
#   1. tofu apply -replace=cloudflare_api_token.tofu -target=cloudflare_api_token.tofu
#   2. copy the new value into the secrets file without printing it:
#        tofu -chdir=tofu state pull \
#          | jq '.resources[] | select(.type == "cloudflare_api_token" and .name == "tofu") | .instances[0].attributes.value' \
#          | sops set --value-stdin secrets/secrets.yml '["cloudflare"]["dns_api_key"]'
#   3. commit the secrets file. Every repo that keeps a copy of this token
#      needs the new value too (see docs/secrets.md).

resource "cloudflare_api_token" "tofu" {
  provider = cloudflare.token_admin
  name     = "aether-tofu"

  policies = [
    {
      effect = "allow"
      permission_groups = [
        { id = "e6d2666161e84845a636613608cee8d5" }, # Zone Write
        { id = "3030687196b94b638145a3953da2b699" }, # Zone Settings Write
        { id = "4755a26eedb94da69e1066d98aa820be" }, # DNS Write
        { id = "c03055bc037c4ea9afb9a9f104b7b721" }, # SSL and Certificates Write
        { id = "fb6778dc191143babbfaa57993f1d275" }, # Zone WAF Write
        { id = "43137f8d07884d3198dc0ee77ca6e79b" }, # Firewall Services Write
        { id = "9ff81cbbe65c400b97d92c3c1033cab6" }, # Cache Settings Write
        { id = "e17beae8b8cb423a99b1730f21238bed" }, # Cache Purge
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.zone.*" = "*"
      })
    },
    {
      effect = "allow"
      permission_groups = [
        { id = "c07321b023e944ff818fec44d8203567" }, # Cloudflare Tunnel Write
        { id = "b05b28e839c54467a7d6cba5d3abb5a3" }, # Access: Audit Logs Read
        { id = "c1fde68c7bcc44588cbb6ddbc16d6480" }, # Account Settings Read
        { id = "366f57075ffc42689627bcf8242a1b6d" }, # Queues Write
        { id = "f7f0eda5697f475c90846e879bab8666" }, # Workers KV Storage Write
        { id = "bf7481a1826f439697cb59a20b22293e" }, # Workers R2 Storage Write
        { id = "e086da7e2179491d91ee5f35b3ca210a" }, # Workers Scripts Write
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.*" = "*"
      })
    },
  ]
}
