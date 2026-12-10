# =============================================================================
# Customer-Managed Cloudflare Authenticated Origin Pulls (mTLS) PKI
# =============================================================================
# Generates a private CA and per-zone client certificates entirely in OpenTofu
# (zero static .crt files in Git) and uploads the client certs to Cloudflare's
# zone-level origin_tls_client_auth API. Only OUR Cloudflare zones possess the
# client keys trusted by link's Caddy (`trust_pool`), eliminating the shared
# global `origin-pull.cloudflare.net` trust surface.

locals {
  cloudflare_aop_zones = toset(["shdr.ch", "seven30.xyz", "attain.ing"])
}

resource "tls_private_key" "cloudflare_aop_ca" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "tls_self_signed_cert" "cloudflare_aop_ca" {
  private_key_pem       = tls_private_key.cloudflare_aop_ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 87600 # 10 years
  early_renewal_hours   = 2160  # 90 days

  subject {
    common_name  = "aether-cloudflare-aop-ca"
    organization = "Aether Homelab"
  }

  allowed_uses = [
    "cert_signing",
    "crl_signing",
  ]
}

resource "tls_private_key" "cloudflare_aop_client" {
  for_each  = local.cloudflare_aop_zones
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_cert_request" "cloudflare_aop_client" {
  for_each        = local.cloudflare_aop_zones
  private_key_pem = tls_private_key.cloudflare_aop_client[each.key].private_key_pem

  subject {
    common_name  = "aop.${each.key}"
    organization = "Aether Homelab"
  }
}

resource "tls_locally_signed_cert" "cloudflare_aop_client" {
  for_each              = local.cloudflare_aop_zones
  cert_request_pem      = tls_cert_request.cloudflare_aop_client[each.key].cert_request_pem
  ca_private_key_pem    = tls_private_key.cloudflare_aop_ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.cloudflare_aop_ca.cert_pem
  validity_period_hours = 43800 # 5 years
  early_renewal_hours   = 720   # 30 days

  allowed_uses = [
    "digital_signature",
    "key_encipherment",
    "client_auth",
  ]
}

resource "cloudflare_authenticated_origin_pulls_certificate" "shdrch_aop_cert" {
  zone_id     = cloudflare_zone.shdrch_domain.id
  certificate = tls_locally_signed_cert.cloudflare_aop_client["shdr.ch"].cert_pem
  private_key = tls_private_key.cloudflare_aop_client["shdr.ch"].private_key_pem

  depends_on = [cloudflare_authenticated_origin_pulls_settings.shdrch_aop]
}

resource "cloudflare_authenticated_origin_pulls_certificate" "seven30_aop_cert" {
  provider    = cloudflare.seven30
  zone_id     = cloudflare_zone.seven30_domain.id
  certificate = tls_locally_signed_cert.cloudflare_aop_client["seven30.xyz"].cert_pem
  private_key = tls_private_key.cloudflare_aop_client["seven30.xyz"].private_key_pem

  depends_on = [cloudflare_authenticated_origin_pulls_settings.seven30_aop]
}

resource "cloudflare_authenticated_origin_pulls_certificate" "attaining_aop_cert" {
  zone_id     = cloudflare_zone.attaining_domain.id
  certificate = tls_locally_signed_cert.cloudflare_aop_client["attain.ing"].cert_pem
  private_key = tls_private_key.cloudflare_aop_client["attain.ing"].private_key_pem

  depends_on = [cloudflare_authenticated_origin_pulls_settings.attaining_aop]
}
