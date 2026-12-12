# =============================================================================
# Shared Platform Coordinates
# =============================================================================
# Static namespace names, L2 VIPs, and service coordinates referenced by
# platform policies/telemetry (Cilium L2 pools, NATS ACLs, OTel scrape targets,
# Grafana datasources, WasmCloud, BuildKit). Kept here so k8s-platform has zero
# back-edges into k8s-apps.

locals {
  gitlab_registry_host      = "registry.gitlab.home.shdr.ch"
  daimyo_orgs               = toset(["personal", "seven30", "qa"])
  daimyo_ns                 = module.namespace["daimyo-system"].name
  daimyo_svc_name           = "daimyo-api"
  game_server_vip           = "10.0.3.13"
  metatron_oast_vip         = "10.0.3.29"
  coder_namespace           = "coder"
  jellyfin_ns               = module.namespace["jellyfin"].name
  litellm_ns                = module.namespace["litellm"].name
  mnemo_namespace           = module.namespace["mnemo"].name
  moira_poller_metrics_port = 9091
  pop_namespace             = module.namespace["pop"].name
  pop_otel_grpc_endpoint    = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4317"
  qbittorrent_ns            = module.namespace["qbittorrent"].name
  turmeric_namespace        = module.namespace["turmeric"].name
}
