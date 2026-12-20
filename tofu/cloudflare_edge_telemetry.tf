# =============================================================================
# Cloudflare — aether-edge-telemetry private buffer per CF account
# =============================================================================
# Provisions Queue (http_pull, 14d), R2 bucket (+ 15d batches/ lifecycle), KV
# namespace, private Worker (`workers_dev = false`, Service-Binding only), and
# one scoped puller API token (via cloudflare.token_admin) per Cloudflare
# account.
#
# Non-sensitive account IDs/names flow to `k8s-apps` via `output.edge_telemetry_accounts`;
# the single scoped token per account flows to OpenBao `kv/aether/edge-telemetry`
# via `tofu/home/openbao_cloud_secrets.tf`.
#
# Prerequisite before first apply: rotate `cloudflare_api_token.tofu` once
# (cloudflare_tofu_token.tf) so `cloudflare.dns_api_key` carries Queues / KV /
# R2 / Workers Scripts Write permissions.

locals {
  edge_telemetry_release       = "921bafa3e4f0285fb51b9bbf11a7f17d3790bae8"
  edge_telemetry_worker_url    = "https://gitlab.home.shdr.ch/api/v4/projects/483/packages/generic/worker/${local.edge_telemetry_release}/worker.js"
  edge_telemetry_worker_sha256 = "ebf714098ca1660ed2f016baed9b6a756de7141c411d8949ea66557fcc328f74"

  edge_telemetry_accounts = {
    seven30 = {
      account_id       = local.cloudflare_seven30.account_id
      queue_id         = module.edge_telemetry_seven30.queue_id
      kv_namespace_id  = module.edge_telemetry_seven30.kv_namespace_id
      r2_bucket        = module.edge_telemetry_seven30.r2_bucket_name
      api_token_env    = "CF_SEVEN30_API_TOKEN"
      openbao_property = "seven30_api_token"
    }
  }

  edge_telemetry_tokens = {
    seven30_api_token = module.edge_telemetry_seven30.puller_api_token
  }
}

module "edge_telemetry_seven30" {
  source = "git::ssh://git@ssh.gitlab.home.shdr.ch:2222/so/aether-edge-telemetry.git//tofu/cf-account?ref=921bafa3e4f0285fb51b9bbf11a7f17d3790bae8"

  providers = {
    cloudflare             = cloudflare.seven30
    cloudflare.token_admin = cloudflare.token_admin
  }

  account_id           = local.cloudflare_seven30.account_id
  account_slug         = "seven30"
  worker_bundle_url    = local.edge_telemetry_worker_url
  worker_bundle_sha256 = local.edge_telemetry_worker_sha256
}
