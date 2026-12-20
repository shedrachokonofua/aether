# =============================================================================
# OpenBao KV Secrets Written from Core Cloud Providers
# =============================================================================
# These two secrets write tokens minted by `core`'s cloud providers (Tailscale,
# Cloudflare, OCI) into the OpenBao KV mount managed by `tofu/identity/`. They
# remain in `core` so `identity` stays 100% free of cloud-provider dependencies.

# The secret values land here via tofu (SOPS/provider outputs -> this resource),
# never via a k8s Secret. Keys are the contract vigil's config documents.
resource "vault_kv_secret_v2" "cloud_audit" {
  mount = var.openbao_kv_mount_path
  name  = "aether/cloud-audit"

  data_json = jsonencode({
    tailscale_client_id              = var.cloud_audit_tailscale_client_id
    tailscale_client_secret          = var.cloud_audit_tailscale_client_secret
    cloudflare_api_token             = var.cloud_audit_cloudflare_api_token
    oci_token_exchange_client_id     = var.cloud_audit_oci_token_exchange_client_id
    oci_token_exchange_client_secret = var.cloud_audit_oci_token_exchange_client_secret
  })
}

# Ephemeral Tailscale OAuth secret (`tag:metatron-guest`) written to OpenBao so
# `metatron-probes`'s ExternalSecret syncs `metatron-tailscale-guest-probe`.
resource "vault_kv_secret_v2" "metatron_tailscale_guest_probe" {
  mount = var.openbao_kv_mount_path
  name  = "aether/kubernetes/metatron-probes/tailscale-guest-probe"
  data_json = jsonencode({
    authkey = var.metatron_tailscale_guest_oauth_secret
  })
}

# Scoped per-account Cloudflare API tokens for aether-edge-telemetry
# (Queues Write + KV Storage Write + R2 Storage Write), placed under
# `aether/kubernetes/turmeric/*` so turmeric's namespace SecretStore can read it.
resource "vault_kv_secret_v2" "edge_telemetry" {
  count     = length(var.edge_telemetry_tokens) > 0 ? 1 : 0
  mount     = var.openbao_kv_mount_path
  name      = "aether/kubernetes/turmeric/edge-telemetry"
  data_json = jsonencode(var.edge_telemetry_tokens)
}
