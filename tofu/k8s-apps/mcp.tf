# =============================================================================
# MCP tool servers
# =============================================================================
# Each third-party MCP server runs here as its own Deployment and Service:
# `http://<server>.mcp.svc.cluster.local:<port>`. They were containers in
# LiteLLM's pod, where one that would not start kept the model gateway unready
# (2026-10-31), and where listening on loopback was the only thing keeping
# other pods out.
#
# None of them asks its caller to sign in (qbittorrent takes a bearer token),
# so the namespace admits only Meridian, and LiteLLM to the servers it still
# routes to (mcp_cilium_network). Each third-party server holds its own
# upstream credential and nothing else: one Secret each, no Kubernetes API
# token. The sole exception is `k8s-ro`, which mounts a dedicated read-only
# ServiceAccount (`k8s-ro-mcp`, zero Secrets, zero exec/portforward, zero
# writes) and enforces strict egress to kube-apiserver + kube-dns only.
#
# A server that only speaks stdio is put on HTTP inside its container by
# supergateway (Node) or mcp-proxy (Python).

locals {
  mcp_namespace = local.namespaces["mcp"]

  # Whether the Google Maps server runs. The variable is marked sensitive only
  # because it arrives beside the API key.
  mcp_google_maps = nonsensitive(local.litellm_google_maps_enabled)

  # Port each server listens on, by server name.
  mcp_port = merge(
    {
      annas         = 8016
      baku          = 8022
      comfyui       = 8008
      espn          = 8080
      finviz        = 8000
      grafana-ro    = 8021
      homeassistant = 8009
      jellyfin      = 8007
      k8s-ro        = 8018
      karakeep      = 8010
      nextcloud     = 8017
      openalex      = 8014
      openfda       = 8013
      pubmed        = 8011
      qbittorrent   = 3000
      ticketmaster  = 8012
      time          = 8003
      tmdb          = 8006
      trivy         = 8019
      yourspotify   = 8015
      yuba-ro       = 8020
    },
    local.mcp_google_maps ? { google-maps = 8004 } : {},
  )

  # The upstream credential each server is given, by server name.
  mcp_secrets = merge(
    {
      annas = {
        ANNAS_SECRET_KEY = local.secrets["annas_archive.secret_key"]
      }
      finviz = {
        FINVIZ_API_KEY = local.secrets["finviz_api_key"]
      }
      grafana-ro = {
        # Reuses Grafana's existing read-only Viewer SA token (k8s-platform/grafana.tf).
        # Rotating it affects Orion too; split a dedicated meridian Viewer SA if needed later.
        GRAFANA_URL                   = "https://${local.grafana_host}"
        GRAFANA_SERVICE_ACCOUNT_TOKEN = local.platform_sec.grafana_orion_sa_token
        MCP_GRAFANA_SERVER_TOKEN      = random_password.grafana_ro_mcp_token_20261227.result
      }
      homeassistant = {
        # Reuses the Prometheus scrape token (owner account): the server's
        # edits log under that user, and rotating it breaks both consumers.
        HOMEASSISTANT_TOKEN = local.secrets["homeassistant.telemetry_token"]
      }
      jellyfin = {
        JELLYFIN_API_KEY = local.secrets["jellyfin.beryl_api_key"]
      }
      karakeep = {
        KARAKEEP_API_KEY = local.secrets["karakeep.mcp_api_key"]
      }
      nextcloud = {
        NEXTCLOUD_MCP_PASSWORD = random_password.nextcloud_mcp_app_password.result
      }
      openalex = {
        OPENALEX_API_KEY = local.secrets["openalex.api_key"]
      }
      qbittorrent = {
        QBIT_MCP_USERNAME   = local.secrets["qbittorrent.username"]
        QBIT_MCP_PASSWORD   = local.secrets["qbittorrent.password"]
        QBIT_MCP_HTTP_TOKEN = random_password.litellm_qbit_mcp.result
      }
      ticketmaster = {
        TICKETMASTER_API_KEY = local.secrets["ticketmaster.api_key"]
      }
      tmdb = {
        TMDB_API_KEY = local.secrets["tmdb_read_access_token"]
      }
      yourspotify = {
        YOUR_SPOTIFY_TOKEN = local.secrets["yourspotify.mcp_public_token"]
      }
    },
    local.mcp_google_maps ? {
      google-maps = {
        GOOGLE_MAPS_API_KEY = local.litellm_google_maps_api_key
      }
    } : {},
  )

  mcp_espn_image          = "registry.gitlab.home.shdr.ch/so/espn-mcp:latest"
  mcp_finviz_image        = "registry.gitlab.home.shdr.ch/shdrch/finviz-mcp-server/main:latest"
  mcp_time_image          = "docker.io/theo01/mcp-time:latest"
  mcp_google_maps_image   = "docker.io/node:22-slim"
  mcp_google_maps_package = "@cablate/mcp-google-map@0.0.52"
  mcp_tmdb_image          = "ghcr.io/cyanheads/tmdb-mcp-server:0.3.0"
  # Pinned: the mutable `mcp` tag moved to a build whose MCP SDK refuses a
  # 0.0.0.0 listener without MCP_ALLOWED_HOSTS/TLS, and crashlooped
  # (2026-10-31).
  mcp_jellyfin_image = "docker.io/knucklessg1/jellyfin-mcp:mcp@sha256:fc371dc6578e12eaba31710bfb447915ab1f4a12fd9005cc89dee77b745e43a2"
  # homeassistant-ai/ha-mcp 9.0.0 (ha-mcp-web, streamable HTTP). Admin token:
  # its 77 default tools include automation, dashboard, registry and system
  # edits; Orion's grant asks before those.
  mcp_homeassistant_image = "ghcr.io/homeassistant-ai/ha-mcp:9.5.0@sha256:ac52bdc92f4b4c88f5aff85f5e1660860823d3486147f82b6726ea9b9d06cbe6"
  # qbittorrent-mcp-rs: granular tools (per-tool gateway and grant policy),
  # distroless multi-arch image. HTTP mode is SSE only, port 3000 hardcoded.
  mcp_qbittorrent_image = "docker.io/nicholaswilde/qbittorrent-mcp-rs:0.3.11@sha256:4091db7d02c0d2aeaae58f99e9105e882cc747cfe823a906e2d16215bb07eb4b"
  # Karakeep's official MCP (@karakeep/mcp) is stdio-only; supergateway serves
  # it as stateless streamable HTTP, one karakeep-mcp process per request.
  mcp_karakeep_image    = "docker.io/node:22-slim"
  mcp_karakeep_packages = "@karakeep/mcp@0.34.0 supergateway@4.2.1"
  # cbcoutinho/nextcloud-mcp-server 0.213.2 (multi-arch index digest): native
  # streamable HTTP, single-user BasicAuth as Shedrach's Nextcloud account.
  mcp_nextcloud_image = "ghcr.io/cbcoutinho/nextcloud-mcp-server:0.265.0@sha256:91a28c888ea0994be0af6c726d58e0e02a9fcb9535efe95202d0586bec940d74"
  # pentafive/your-spotify-mcp v0.2.3 (commit 9e0e606, Apache-2.0, not on npm):
  # Your Spotify listening-history analytics, stdio-only. Built at start from
  # the commit tarball (sha256 checked) and served by supergateway like Karakeep.
  mcp_yourspotify_source = "https://codeload.github.com/pentafive/your-spotify-mcp/tar.gz/9e0e6068d2eebf7a0df697dee0df78667881c727"
  mcp_yourspotify_sha256 = "ff924bfcc3b61561ec79147fb0777b97608331e601e549151cdd7299319cc6fa"
  # SokolskyNikita/annas-mcp v0.8.2 (MIT): stdio-only, bridged by mcp-proxy.
  # It replaced iosifache/annas-mcp v0.1 on 2026-11-24: Anna's Archive put
  # search behind a DDoS-Guard browser check, v0.1 scraped the page signed
  # out and answered "No books found" to every query. This one signs in with
  # the membership key (search needs Lucky Librarian or higher) and keeps the
  # same tool names and ANNAS_* variables. Verify the release archive before
  # extracting the binary; downloads live on NFS HDD.
  mcp_annas_version = "0.8.2"
  mcp_annas_sha256 = {
    amd64 = "66a06de94026eeca63f1e9979451758f54acbfa91a0fa89027c59d1bc03fafe7"
    arm64 = "a422b8d21911706b2c8084c9da7adeb2ea55230a0820240c6bbac8353922a301"
  }
  # cyanheads/pubmed-mcp-server 2.12.2: NCBI E-utilities PubMed/PMC server,
  # native streamable HTTP (multi-arch index digest). Read-only, keyless.
  mcp_pubmed_image = "ghcr.io/cyanheads/pubmed-mcp-server:2.12.6@sha256:d0e46fb8c7524b03e1aef3fdc5b53ccb508918af1a44ab6ddd37e44d7d737f95"
  # cyanheads/openfda-mcp-server 0.10.0: openFDA drug/device/food/tobacco
  # server, native streamable HTTP (multi-arch index digest). Read-only, keyless.
  mcp_openfda_image = "ghcr.io/cyanheads/openfda-mcp-server:0.11.4@sha256:095be543ec6db15539a64265e92f1abf08c5e671fe806dfa01ad342e01e7125d"
  # cyanheads/openalex-mcp-server 0.11.1: OpenAlex scholarly-works server,
  # native streamable HTTP (multi-arch index digest). Read-only; account key
  # (openalex.api_key) for the larger daily budget.
  mcp_openalex_image = "ghcr.io/cyanheads/openalex-mcp-server:0.11.3@sha256:dc54ba6d9a553b81bed1019f652b38f774e1bc14d56c293a598c6df207008d63"
  # sourabhmadur/ticketmaster-mcp (commit bc3367d, tarball sha256 4825ec19...):
  # Ticketmaster Discovery API v2 events/attractions/venues, stdio only, so it
  # runs behind the same mcp-proxy bridge as comfy-mcp. Dependencies are pinned
  # explicitly (its own pins are open ranges); the base image by index digest.
  mcp_ticketmaster_image   = "docker.io/python:3.15-slim@sha256:b70a7fb3e60ceaf202ec9643be7d05cfddd334840ec58c54cda64242d743e41d"
  mcp_ticketmaster_package = "https://github.com/sourabhmadur/ticketmaster-mcp/archive/bc3367d251e5d1877f7222d23826a2bbe2be383e.tar.gz#sha256=4825ec19ecd764b6c76e1a977fe875c62fe0f27741c912129ae80881e0a99603"
  mcp_ticketmaster_deps    = "mcp==1.30.0 httpx==0.28.1 python-dotenv==1.2.4"
  # Official Comfy-Org comfy-mcp is stdio-only and needs mcp>=2; mcp-proxy
  # (mcp<2) bridges it to streamable HTTP, so each gets its own venv.
  mcp_comfyui_image    = "docker.io/python:3.15-slim"
  mcp_comfyui_packages = "comfy-mcp==0.10.0 comfy-cli==1.22.0"
  mcp_proxy_package    = "mcp-proxy==0.13.0"
  mcp_espn_host        = "espn-mcp.home.shdr.ch"
  # containers/kubernetes-mcp-server v0.1.3 (multi-arch index digest: amd64 +
  # arm64): native Go streamable HTTP MCP server for read-only cluster
  # inspection. Runs non-root (65532:65532) with read_only = true and
  # v1/Secret denied in TOML, enforced at the API boundary by a dedicated
  # get/list/watch-only ClusterRole (k8s-ro-mcp).
  mcp_k8s_ro_image = "quay.io/containers/kubernetes_mcp_server:v0.2.0@sha256:2435ffc744a763df4df29369b222ff4dac98a23ac10493ecf464b7ececd483e0"
  # aquasecurity/trivy 0.77.0 (multi-arch OCI index digest: amd64 + arm64) paired
  # with static aquasecurity/trivy-mcp v0.0.20 binary (SHA256-verified per arch).
  # Read-only remote image vulnerability scanner; Meridian exposes only
  # scan_image, findings_list, findings_get, and trivy_version (no filesystem or
  # repository scans), and Cilium restricts egress to public HTTPS + kube-dns.
  mcp_trivy_image       = "ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36"
  mcp_trivy_mcp_version = "0.0.20"
  mcp_trivy_mcp_sha256 = {
    amd64 = "5168a3da88af9f39b12096e2686416f09f306b7320559b757fe5fca0d5d8e468"
    arm64 = "9a1e548f071eebad6404fbf9bec867bd2be3f378234cd9fbbaac563b99d31a58"
  }
  # linux/amd64 image published by so/yuba CI (d52e08e, pipeline 32670, job 123165)
  # via Dockerfile.mcp (static CGO_ENABLED=0 yuba binary + supergateway@4.2.1).
  mcp_yuba_ro_image = "registry.gitlab.home.shdr.ch/so/yuba/mcp@sha256:b361f33aa51bb6c185a7c6816c0ab6e6eb2af73f058adfababacc4bc4488c516"
  # grafana/mcp-grafana v2.10.0 (multi-arch OCI index digest: amd64 + arm64).
  # Runs non-root (1000:1000) in read-only alerting mode over streamable HTTP.
  mcp_grafana_ro_image = "docker.io/grafana/mcp-grafana:2.10.0@sha256:9386f8f1779b6bdbe25e50b54754348bbea39f1e37894f4e1601c18e2cef983d"
  # Built by so/baku-mcp CI (linux/amd64): Baku + Blood + supergateway@4.2.1.
  # Tracks mutable :latest so aether-k8s-roller rolls mcp/baku automatically
  # on every push to so/baku-mcp main (Renovate + scripts/bump-baku.sh).
  mcp_baku_image     = "registry.gitlab.home.shdr.ch/so/baku-mcp:latest"
  mcp_yuba_ro_source = yamldecode(file("${path.module}/../../yuba.yml"))
  mcp_yuba_ro_config = yamlencode({
    version = 1
    repo_id = local.mcp_yuba_ro_source.repo_id
    ledger = {
      backend        = "s3"
      bucket         = "$${YUBA_LEDGER_BUCKET}"
      region         = "us-east-1"
      prefix         = "yuba/"
      sse_kms_key_id = "$${YUBA_LEDGER_KMS_KEY}"
    }
    stacks = {
      for name, st in local.mcp_yuba_ro_source.stacks : name => merge(
        { engine = st.engine },
        can(st.dir) ? { dir = st.dir } : {},
        can(st.state_key) ? { state_key = st.state_key } : {},
        can(st.depends_on) ? { depends_on = st.depends_on } : {},
        can(st.apply_enabled) ? { apply_enabled = st.apply_enabled } : {},
        can(st.flake) ? { flake = st.flake } : {},
        can(st.hosts) ? { hosts = st.hosts } : {},
        can(st.goose) ? { goose = st.goose } : {},
      )
    }
  })
}

resource "kubernetes_secret_v1" "mcp" {
  for_each = toset(nonsensitive(keys(local.mcp_secrets)))

  metadata {
    name      = each.key
    namespace = local.mcp_namespace
  }

  data = local.mcp_secrets[each.key]
  type = "Opaque"
}

# espn and finviz are built in GitLab.
resource "kubernetes_secret_v1" "mcp_gitlab_registry" {
  metadata {
    name      = "gitlab-registry"
    namespace = local.mcp_namespace
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.litellm_registry_host) = {
          username = local.litellm_registry_user
          password = local.litellm_registry_pass
          auth     = base64encode("${local.litellm_registry_user}:${local.litellm_registry_pass}")
        }
      }
    })
  }
}

# espn alone is also reached at its own hostname, with no sign-in, for testing
# the server while it is being developed.
resource "kubernetes_manifest" "mcp_espn_route" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "espn"
      namespace = local.mcp_namespace
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.mcp_espn_host]
      rules = [{
        backendRefs = [{
          name = kubernetes_service_v1.mcp["espn"].metadata[0].name
          port = local.mcp_port["espn"]
        }]
      }]
    }
  }
}

resource "kubernetes_service_v1" "mcp" {
  for_each = local.mcp_port

  metadata {
    name      = each.key
    namespace = local.mcp_namespace
    labels    = { app = each.key }
  }

  spec {
    selector = { app = each.key }
    port {
      name        = "mcp"
      port        = each.value
      target_port = each.value
    }
  }
}

# Only Meridian reaches a server. Health probes come from the node, which
# Cilium admits without a rule.
resource "kubernetes_manifest" "mcp_cilium_network" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "mcp-ingress"
      namespace = local.mcp_namespace
    }
    spec = {
      endpointSelector = {}
      ingress = [
        {
          fromEndpoints = [{ matchLabels = { "io.kubernetes.pod.namespace" = local.meridian_namespace, "app.kubernetes.io/name" = "meridian" } }]
          toPorts = [{
            ports = [for port in distinct(values(local.mcp_port)) : { port = tostring(port), protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

# The gateway that serves espn's test hostname reaches espn alone.
resource "kubernetes_manifest" "mcp_espn_cilium_network" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "espn-test-hostname"
      namespace = local.mcp_namespace
    }
    spec = {
      endpointSelector = { matchLabels = { app = "espn" } }
      ingress = [{
        fromEntities = ["ingress"]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["espn"]), protocol = "TCP" }]
        }]
      }]
    }
  }
}

# The annas server writes what it downloads to the folder LiteLLM's pod used
# (claim annas-downloads in the litellm namespace, which still owns the
# folder). A claim cannot be shared across namespaces, so this is a second,
# static volume over that volume's own NFS subdirectory, as for the `orion`
# agent's read-only copy (litellm.tf).
resource "kubernetes_persistent_volume_v1" "mcp_annas_downloads" {

  metadata {
    name = "mcp-annas-downloads"
  }

  spec {
    capacity = { storage = "50Gi" }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = local.platform_cfg.storage_class_nfs_hdd

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "mcp-annas-downloads"
        volume_attributes = {
          server = local.nfs_server_ip
          share  = "/mnt/hdd/data/${kubernetes_persistent_volume_claim_v1.litellm_annas_downloads.spec[0].volume_name}"
        }
      }
    }

    mount_options = ["nfsvers=4.1", "hard", "nointr"]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "mcp_annas_downloads" {
  metadata {
    name      = "annas-downloads"
    namespace = local.mcp_namespace
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = local.platform_cfg.storage_class_nfs_hdd
    volume_name        = kubernetes_persistent_volume_v1.mcp_annas_downloads.metadata[0].name

    resources {
      requests = { storage = "50Gi" }
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_finviz" {
  metadata {
    name      = "finviz"
    namespace = local.mcp_namespace
    labels    = { app = "finviz" }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "finviz" }
    }

    template {
      metadata {
        labels = { app = "finviz" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["finviz"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        image_pull_secrets {
          name = kubernetes_secret_v1.mcp_gitlab_registry.metadata[0].name
        }

        container {
          name              = "finviz"
          image             = local.mcp_finviz_image
          image_pull_policy = "Always"

          port {
            container_port = local.mcp_port["finviz"]
            name           = "finviz"
          }

          env {
            name  = "MCP_TRANSPORT"
            value = "streamable-http"
          }

          env {
            name  = "MCP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_PORT"
            value = tostring(local.mcp_port["finviz"])
          }

          env {
            name = "FINVIZ_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["finviz"].metadata[0].name
                key  = "FINVIZ_API_KEY"
              }
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
      # Keel rewrites these when :latest moves.
      metadata[0].annotations["kubernetes.io/change-cause"],
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_time" {
  metadata {
    name      = "time"
    namespace = local.mcp_namespace
    labels    = { app = "time" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "time" }
    }

    template {
      metadata {
        labels = { app = "time" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "time"
          image = local.mcp_time_image
          args  = ["--transport", "stream", "--address", "http://0.0.0.0:${local.mcp_port["time"]}/mcp"]

          port {
            container_port = local.mcp_port["time"]
            name           = "time-mcp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_google_maps" {
  count = local.mcp_google_maps ? 1 : 0

  metadata {
    name      = "google-maps"
    namespace = local.mcp_namespace
    labels    = { app = "google-maps" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "google-maps" }
    }

    template {
      metadata {
        labels = { app = "google-maps" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["google-maps"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name    = "google-maps"
          image   = local.mcp_google_maps_image
          command = ["npx", "-y", local.mcp_google_maps_package, "--host", "0.0.0.0", "--port", tostring(local.mcp_port["google-maps"])]

          port {
            container_port = local.mcp_port["google-maps"]
            name           = "google-maps"
          }

          env {
            name = "GOOGLE_MAPS_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["google-maps"].metadata[0].name
                key  = "GOOGLE_MAPS_API_KEY"
              }
            }
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "512Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_espn" {
  metadata {
    name      = "espn"
    namespace = local.mcp_namespace
    labels    = { app = "espn" }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "espn" }
    }

    template {
      metadata {
        labels = { app = "espn" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        image_pull_secrets {
          name = kubernetes_secret_v1.mcp_gitlab_registry.metadata[0].name
        }

        container {
          name              = "espn"
          image             = local.mcp_espn_image
          command           = ["espn-mcp", "--http", "8080"]
          image_pull_policy = "Always"

          port {
            name           = "espn-mcp"
            container_port = local.mcp_port["espn"]
            protocol       = "TCP"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["espn"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["espn"]
            }
            initial_delay_seconds = 15
            period_seconds        = 30
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
      # Keel rewrites these when :latest moves.
      metadata[0].annotations["kubernetes.io/change-cause"],
      spec[0].template[0].metadata[0].annotations["keel.sh/update-time"],
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_tmdb" {
  metadata {
    name      = "tmdb"
    namespace = local.mcp_namespace
    labels    = { app = "tmdb" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "tmdb" }
    }

    template {
      metadata {
        labels = { app = "tmdb" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["tmdb"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "tmdb"
          image = local.mcp_tmdb_image
          # Native Streamable HTTP; auth is TMDB v4 Read Access Token (Bearer).

          port {
            container_port = local.mcp_port["tmdb"]
            name           = "tmdb-mcp"
          }

          env {
            name  = "MCP_TRANSPORT_TYPE"
            value = "http"
          }

          env {
            name  = "MCP_HTTP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_HTTP_PORT"
            value = tostring(local.mcp_port["tmdb"])
          }

          env {
            name  = "MCP_AUTH_MODE"
            value = "none"
          }

          env {
            name  = "MCP_LOG_LEVEL"
            value = "info"
          }

          env {
            name = "TMDB_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["tmdb"].metadata[0].name
                key  = "TMDB_API_KEY"
              }
            }
          }


          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["tmdb"]
            }
            initial_delay_seconds = 15
            period_seconds        = 10
            failure_threshold     = 12
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["tmdb"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_pubmed" {
  metadata {
    name      = "pubmed"
    namespace = local.mcp_namespace
    labels    = { app = "pubmed" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "pubmed" }
    }

    template {
      metadata {
        labels = { app = "pubmed" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "pubmed"
          image = local.mcp_pubmed_image
          # Native Streamable HTTP, stateless, no sign-in. Keyless NCBI E-utilities (3 req/s, paced by
          # the server's own request queue); no secrets. Unpaywall stays off
          # because UNPAYWALL_EMAIL is unset.

          env {
            name  = "MCP_TRANSPORT_TYPE"
            value = "http"
          }

          env {
            name  = "MCP_HTTP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_HTTP_PORT"
            value = tostring(local.mcp_port["pubmed"])
          }

          env {
            name  = "MCP_SESSION_MODE"
            value = "stateless"
          }

          env {
            name  = "MCP_AUTH_MODE"
            value = "none"
          }

          env {
            name  = "MCP_LOG_LEVEL"
            value = "info"
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["pubmed"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 12
          }

          liveness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["pubmed"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_openfda" {
  metadata {
    name      = "openfda"
    namespace = local.mcp_namespace
    labels    = { app = "openfda" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "openfda" }
    }

    template {
      metadata {
        labels = { app = "openfda" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "openfda"
          image = local.mcp_openfda_image
          # Native Streamable HTTP, stateless, no sign-in. Keyless openFDA (1K requests/day per IP;
          # OPENFDA_API_KEY unset); no secrets. DataCanvas staging is off, but
          # the server still lists the openfda_dataframe_* tools (they answer
          # canvas_disabled), so the gateway allowlists the 12 real tools.

          env {
            name  = "MCP_TRANSPORT_TYPE"
            value = "http"
          }

          env {
            name  = "MCP_HTTP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_HTTP_PORT"
            value = tostring(local.mcp_port["openfda"])
          }

          env {
            name  = "MCP_SESSION_MODE"
            value = "stateless"
          }

          env {
            name  = "MCP_AUTH_MODE"
            value = "none"
          }

          env {
            name  = "MCP_LOG_LEVEL"
            value = "info"
          }

          env {
            name  = "CANVAS_PROVIDER_TYPE"
            value = "none"
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["openfda"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 12
          }

          liveness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["openfda"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_openalex" {
  metadata {
    name      = "openalex"
    namespace = local.mcp_namespace
    labels    = { app = "openalex" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "openalex" }
    }

    template {
      metadata {
        labels = { app = "openalex" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["openalex"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "openalex"
          image = local.mcp_openalex_image
          # Native Streamable HTTP, stateless, no sign-in. OPENALEX_API_KEY is Shedrach's free OpenAlex
          # account key (sops openalex.api_key: $1/day budget, 10K credits on
          # 2026-11-15, against the anonymous tier); OPENALEX_MAILTO unset.

          env {
            name  = "MCP_TRANSPORT_TYPE"
            value = "http"
          }

          env {
            name  = "MCP_HTTP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_HTTP_PORT"
            value = tostring(local.mcp_port["openalex"])
          }

          env {
            name  = "MCP_SESSION_MODE"
            value = "stateless"
          }

          env {
            name  = "MCP_AUTH_MODE"
            value = "none"
          }

          env {
            name  = "MCP_LOG_LEVEL"
            value = "info"
          }

          env {
            name = "OPENALEX_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["openalex"].metadata[0].name
                key  = "OPENALEX_API_KEY"
              }
            }
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["openalex"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 12
          }

          liveness_probe {
            exec {
              command = ["bun", "-e", "fetch('http://127.0.0.1:${local.mcp_port["openalex"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_ticketmaster" {
  metadata {
    name      = "ticketmaster"
    namespace = local.mcp_namespace
    labels    = { app = "ticketmaster" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "ticketmaster" }
    }

    template {
      metadata {
        labels = { app = "ticketmaster" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["ticketmaster"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "ticketmaster"
          image = local.mcp_ticketmaster_image
          # No sign-in. The server is stdio-only; mcp-proxy serves it as streamable
          # HTTP (one stdio child per session). Read-only Discovery API v2 (6
          # tools, no purchase flow). The consumer key reaches the child as
          # TICKETMASTER_API_KEY via --pass-environment and is never a tool
          # argument. It travels in the Discovery request query string, so the
          # child's httpx request logger is raised to WARNING to keep the key
          # out of container logs.
          command = ["sh", "-c", <<-EOT
            set -e
            python -m venv /opt/tm && /opt/tm/bin/pip install --no-cache-dir --quiet ${local.mcp_ticketmaster_deps} "${local.mcp_ticketmaster_package}"
            python -m venv /opt/proxy && /opt/proxy/bin/pip install --no-cache-dir --quiet ${local.mcp_proxy_package}
            exec /opt/proxy/bin/mcp-proxy --host 0.0.0.0 --port ${local.mcp_port["ticketmaster"]} --pass-environment -- /opt/tm/bin/python -c 'import logging; logging.getLogger("httpx").setLevel(logging.WARNING); from ticketmaster_mcp.server import main; main()'
          EOT
          ]

          env {
            name = "TICKETMASTER_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["ticketmaster"].metadata[0].name
                key  = "TICKETMASTER_API_KEY"
              }
            }
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["ticketmaster"]}/status', timeout=4)"]
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 18
          }

          liveness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["ticketmaster"]}/status', timeout=4)"]
            }
            initial_delay_seconds = 120
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_jellyfin" {
  metadata {
    name      = "jellyfin"
    namespace = local.mcp_namespace
    labels    = { app = "jellyfin" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "jellyfin" }
    }

    template {
      metadata {
        labels = { app = "jellyfin" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["jellyfin"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "jellyfin"
          image = local.mcp_jellyfin_image
          # Native Streamable HTTP; auth is a dedicated Jellyfin API key.
          # Condensed mode: 3 action-routed tools instead of 368 1:1 API tools.

          port {
            container_port = local.mcp_port["jellyfin"]
            name           = "jellyfin-mcp"
          }

          env {
            name  = "TRANSPORT"
            value = "streamable-http"
          }

          env {
            name  = "HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "PORT"
            value = tostring(local.mcp_port["jellyfin"])
          }

          env {
            name  = "MCP_TOOL_MODE"
            value = "condensed"
          }

          env {
            name  = "ENABLE_OTEL"
            value = "True"
          }

          env {
            name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
            value = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4318"
          }

          env {
            name  = "OTEL_SERVICE_NAME"
            value = "jellyfin-mcp"
          }

          env {
            name  = "OTEL_RESOURCE_ATTRIBUTES"
            value = "service.namespace=mcp,deployment.environment.name=home"
          }

          env {
            name  = "JELLYFIN_URL"
            value = "http://jellyfin.${local.jellyfin_ns}.svc.cluster.local:${local.jellyfin_port}"
          }

          env {
            name = "JELLYFIN_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["jellyfin"].metadata[0].name
                key  = "JELLYFIN_API_KEY"
              }
            }
          }

          readiness_probe {
            http_get {
              path = "/health"
              port = local.mcp_port["jellyfin"]
            }
            initial_delay_seconds = 15
            period_seconds        = 10
            failure_threshold     = 12
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = local.mcp_port["jellyfin"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_homeassistant" {
  metadata {
    name      = "homeassistant"
    namespace = local.mcp_namespace
    labels    = { app = "homeassistant" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "homeassistant" }
    }

    template {
      metadata {
        labels = { app = "homeassistant" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["homeassistant"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "homeassistant"
          image = local.mcp_homeassistant_image
          # Standard-mode HTTP has no sign-in beyond the URL path. Home
          # Assistant's API goes through the home
          # Caddy (ha.home.shdr.ch), so the admin token never crosses the LAN
          # in plaintext.
          command = ["ha-mcp-web"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 999
            run_as_group               = 999
            capabilities { drop = ["ALL"] }
          }

          env {
            name  = "HOMEASSISTANT_URL"
            value = "https://ha.home.shdr.ch"
          }

          env {
            name = "HOMEASSISTANT_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["homeassistant"].metadata[0].name
                key  = "HOMEASSISTANT_TOKEN"
              }
            }
          }

          env {
            name  = "MCP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "MCP_PORT"
            value = tostring(local.mcp_port["homeassistant"])
          }

          # Unauthenticated {"status":"ok"} for the exec probes below.
          env {
            name  = "MCP_HEALTHZ"
            value = "true"
          }

          # The settings UI can re-enable tools and flip safety flags; this
          # file is the only configuration.
          env {
            name  = "HA_MCP_DISABLE_SETTINGS_UI"
            value = "true"
          }

          env {
            name  = "HA_MCP_DISABLE_UPDATE_CHECK"
            value = "true"
          }

          # Otherwise a startup pass can opt itself in and ask HACS to refresh
          # repositories on every restart.
          env {
            name  = "HAMCP_HACS_REFRESH_AFTER_UPDATE"
            value = "false"
          }

          # Tool config and the pre-edit auto-backups (ha_manage_backup
          # restores them). emptyDir: they last for the pod's lifetime only.
          env {
            name  = "HA_MCP_CONFIG_DIR"
            value = "/data"
          }

          volume_mount {
            name       = "ha-mcp-data"
            mount_path = "/data"
          }

          volume_mount {
            name       = "ha-mcp-tmp"
            mount_path = "/tmp"
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["homeassistant"]}/healthz', timeout=5)"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 6
            failure_threshold     = 12
          }

          liveness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["homeassistant"]}/healthz', timeout=5)"]
            }
            initial_delay_seconds = 45
            period_seconds        = 30
            timeout_seconds       = 6
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "192Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "768Mi"
            }
          }
        }

        volume {
          name = "ha-mcp-data"
          empty_dir {
            size_limit = "256Mi"
          }
        }

        volume {
          name = "ha-mcp-tmp"
          empty_dir {
            size_limit = "64Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_karakeep" {
  metadata {
    name      = "karakeep"
    namespace = local.mcp_namespace
    labels    = { app = "karakeep" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "karakeep" }
    }

    template {
      metadata {
        labels = { app = "karakeep" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["karakeep"].data)))
        }
      }

      spec {
        # The pause process becomes PID 1 and collects orphaned child processes.
        share_process_namespace         = true
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "karakeep"
          image = local.mcp_karakeep_image
          # supergateway has no sign-in here, and the API key acts as
          # Shedrach's Karakeep account.
          command = ["sh", "-c", <<-EOT
            set -e
            npm install -g --no-fund --no-audit --loglevel=error ${local.mcp_karakeep_packages}
            exec supergateway --stdio karakeep-mcp --outputTransport streamableHttp --host 0.0.0.0 --port ${local.mcp_port["karakeep"]} --healthEndpoint /healthz
          EOT
          ]

          env {
            name  = "KARAKEEP_API_ADDR"
            value = "http://karakeep.${local.karakeep_ns}.svc.cluster.local:${local.karakeep_port}"
          }

          env {
            name = "KARAKEEP_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["karakeep"].metadata[0].name
                key  = "KARAKEEP_API_KEY"
              }
            }
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["node", "-e", "fetch('http://127.0.0.1:${local.mcp_port["karakeep"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 15
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 18
          }

          liveness_probe {
            exec {
              command = ["node", "-e", "fetch('http://127.0.0.1:${local.mcp_port["karakeep"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 120
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_nextcloud" {
  metadata {
    name      = "nextcloud"
    namespace = local.mcp_namespace
    labels    = { app = "nextcloud" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "nextcloud" }
    }

    template {
      metadata {
        labels = { app = "nextcloud" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["nextcloud"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "nextcloud"
          image = local.mcp_nextcloud_image
          # No sign-in here. Signs in to
          # Nextcloud as Shedrach's account with a dedicated app password
          # (nextcloud.tf), so it reaches everything he can. Only the Files,
          # Sharing, Calendar and Contacts tools register; semantic search
          # stays off (the default).
          command = [
            "/opt/venv/bin/nextcloud-mcp-server", "run",
            "--host", "0.0.0.0",
            "--port", tostring(local.mcp_port["nextcloud"]),
            "--transport", "streamable-http",
            "--enable-app", "webdav",
            "--enable-app", "sharing",
            "--enable-app", "calendar",
            "--enable-app", "contacts",
          ]

          env {
            name  = "NEXTCLOUD_HOST"
            value = "http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local"
          }

          # Browser-facing base for the deep links in tool results.
          env {
            name  = "NEXTCLOUD_PUBLIC_URL"
            value = "https://${local.nextcloud_host}"
          }

          env {
            name  = "NEXTCLOUD_USERNAME"
            value = local.nextcloud_mcp_uid
          }

          env {
            name = "NEXTCLOUD_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["nextcloud"].metadata[0].name
                key  = "NEXTCLOUD_MCP_PASSWORD"
              }
            }
          }

          # Probed from inside the container.
          # Neither endpoint calls Nextcloud, so its outages do not restart
          # this container.
          readiness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["nextcloud"]}/health/ready', timeout=4)"]
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 18
          }

          liveness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["nextcloud"]}/health/live', timeout=4)"]
            }
            initial_delay_seconds = 60
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_yourspotify" {
  metadata {
    name      = "yourspotify"
    namespace = local.mcp_namespace
    labels    = { app = "yourspotify" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "yourspotify" }
    }

    template {
      metadata {
        labels = { app = "yourspotify" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["yourspotify"].data)))
        }
      }

      spec {
        # The pause process becomes PID 1 and collects orphaned child processes.
        share_process_namespace         = true
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "yourspotify"
          image = local.mcp_karakeep_image
          # supergateway has no sign-in here. YOUR_SPOTIFY_TOKEN is
          # Your Spotify's public (share) token: it reads Shedrach's stats and
          # is sent as ?token=, so the server logs no requests. No Spotify Web
          # API credentials, so the playback/playlist tools never register.
          command = ["sh", "-c", <<-EOT
            set -e
            cd /tmp
            node -e "fetch('${local.mcp_yourspotify_source}').then(r => { if (!r.ok) throw new Error(r.status); return r.arrayBuffer(); }).then(b => require('fs').writeFileSync('src.tgz', Buffer.from(b)))"
            echo "${local.mcp_yourspotify_sha256}  src.tgz" | sha256sum -c -
            rm -rf app && mkdir app && tar xzf src.tgz -C app --strip-components=1
            cd app
            npm ci --no-fund --no-audit --loglevel=error
            npm run build --silent
            npm install -g --no-fund --no-audit --loglevel=error supergateway@4.2.1
            exec supergateway --stdio "node /tmp/app/build/index.js" --outputTransport streamableHttp --host 0.0.0.0 --port ${local.mcp_port["yourspotify"]} --healthEndpoint /healthz
          EOT
          ]

          env {
            name  = "YOUR_SPOTIFY_API_URL"
            value = "http://yourspotify-api.${local.yourspotify_ns}.svc.cluster.local:${local.yourspotify_api_port}"
          }

          env {
            name = "YOUR_SPOTIFY_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["yourspotify"].metadata[0].name
                key  = "YOUR_SPOTIFY_TOKEN"
              }
            }
          }

          # Probed from inside the container.
          readiness_probe {
            exec {
              command = ["node", "-e", "fetch('http://127.0.0.1:${local.mcp_port["yourspotify"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 30
          }

          liveness_probe {
            exec {
              command = ["node", "-e", "fetch('http://127.0.0.1:${local.mcp_port["yourspotify"]}/healthz').then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
            }
            initial_delay_seconds = 300
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_annas" {
  metadata {
    name      = "annas"
    namespace = local.mcp_namespace
    labels    = { app = "annas" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "annas" }
    }

    template {
      metadata {
        labels = { app = "annas" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["annas"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "annas"
          image = local.mcp_ticketmaster_image
          # Bridged by mcp-proxy, like Ticketmaster. Pin the mirror: automatic
          # discovery sends membership requests to third-party-selected hosts.
          command = ["sh", "-c", <<-EOT
            set -e
            python - <<'PY'
            import hashlib, io, os, platform, tarfile, urllib.request
            arch = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]
            expected = ${jsonencode(local.mcp_annas_sha256)}
            name = "annas-mcp_${local.mcp_annas_version}_linux_" + arch
            url = "https://github.com/SokolskyNikita/annas-mcp/releases/download/v${local.mcp_annas_version}/" + name + ".tar.xz"
            with urllib.request.urlopen(url, timeout=60) as response:
                data = response.read()
            if hashlib.sha256(data).hexdigest() != expected[arch]:
                raise RuntimeError("Anna's MCP release checksum mismatch")
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:xz") as archive:
                with archive.extractfile(name + "/annas-mcp") as source, open("/opt/annas-mcp", "wb") as target:
                    target.write(source.read())
            os.chmod("/opt/annas-mcp", 0o755)
            PY
            python -m venv /opt/proxy && /opt/proxy/bin/pip install --no-cache-dir --quiet ${local.mcp_proxy_package}
            exec /opt/proxy/bin/mcp-proxy --host 0.0.0.0 --port ${local.mcp_port["annas"]} --pass-environment -- /opt/annas-mcp mcp
          EOT
          ]

          env {
            name  = "ANNAS_BASE_URL"
            value = "annas-archive.gl"
          }
          # Only the mirror above gets the membership key: no automatic pick.
          env {
            name  = "ANNAS_AUTO_BASE_URL"
            value = "false"
          }
          env {
            name  = "ANNAS_DOWNLOAD_PATH"
            value = "/downloads"
          }
          env {
            name = "ANNAS_SECRET_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["annas"].metadata[0].name
                key  = "ANNAS_SECRET_KEY"
              }
            }
          }

          volume_mount {
            name       = "annas-downloads"
            mount_path = "/downloads"
          }

          readiness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["annas"]}/status', timeout=4)"]
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 30
          }
          liveness_probe {
            exec {
              command = ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.mcp_port["annas"]}/status', timeout=4)"]
            }
            initial_delay_seconds = 300
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          resources {
            requests = {
              cpu    = "20m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }

        volume {
          name = "annas-downloads"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.mcp_annas_downloads.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_qbittorrent" {
  metadata {
    name      = "qbittorrent"
    namespace = local.mcp_namespace
    labels    = { app = "qbittorrent" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "qbittorrent" }
    }

    template {
      metadata {
        labels = { app = "qbittorrent" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["qbittorrent"].data)))
        }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "qbittorrent"
          image = local.mcp_qbittorrent_image
          # SSE MCP on 0.0.0.0:3000 (hardcoded), bearer-token gated; logs in to
          # the WebUI with the exporter's credentials. Env keys are
          # QBITTORRENT_ + config key, so the instance fields carry a second
          # QBITTORRENT_ (upstream README's QBITTORRENT_HOST is ignored).

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["qbittorrent"]
            name           = "qbit-mcp"
          }

          env {
            name  = "QBITTORRENT_SERVER_MODE"
            value = "http"
          }

          env {
            name  = "QBITTORRENT_QBITTORRENT_HOST"
            value = "http://qbittorrent.${local.qbittorrent_ns}.svc.cluster.local:${local.qbittorrent_port}"
          }

          # Re-login only happens in this sync poll, so it bounds recovery
          # after a qBittorrent restart; it also keeps the WebUI session warm.
          env {
            name  = "QBITTORRENT_POLLING_INTERVAL_MS"
            value = "10000"
          }

          env {
            name = "QBITTORRENT_QBITTORRENT_USERNAME"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["qbittorrent"].metadata[0].name
                key  = "QBIT_MCP_USERNAME"
              }
            }
          }

          env {
            name = "QBITTORRENT_QBITTORRENT_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["qbittorrent"].metadata[0].name
                key  = "QBIT_MCP_PASSWORD"
              }
            }
          }

          env {
            name = "QBITTORRENT_HTTP_AUTH_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.mcp["qbittorrent"].metadata[0].name
                key  = "QBIT_MCP_HTTP_TOKEN"
              }
            }
          }

          # No health endpoint and /sse needs the token: probe the socket.
          readiness_probe {
            tcp_socket {
              port = local.mcp_port["qbittorrent"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            tcp_socket {
              port = local.mcp_port["qbittorrent"]
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              cpu    = "200m"
              memory = "128Mi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_deployment_v1" "mcp_comfyui" {
  metadata {
    name      = "comfyui"
    namespace = local.mcp_namespace
    labels    = { app = "comfyui" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "comfyui" }
    }

    template {
      metadata {
        labels = { app = "comfyui" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "comfyui"
          image = local.mcp_comfyui_image
          # The tools submit arbitrary ComfyUI workflows.
          #
          # comfy-cli refuses to read /object_info from a non-loopback host in
          # local mode (its SSRF guard), which breaks generate_image,
          # run_template --param, nodes, validate and the slot tools. A TCP
          # forwarder on 127.0.0.1:8188 to the in-cluster ComfyUI makes it the
          # default local target, so no COMFY_LOCAL_URL/COMFYUI_URL is set.
          # COMFY_API_KEY is deliberately unset so partner (paid) nodes cannot
          # spend.
          command = ["sh", "-c", <<-EOT
            set -e
            python -m venv /opt/comfy && /opt/comfy/bin/pip install --no-cache-dir --quiet ${local.mcp_comfyui_packages}
            python -m venv /opt/proxy && /opt/proxy/bin/pip install --no-cache-dir --quiet ${local.mcp_proxy_package}
            cat > /opt/forward.py <<'PY'
            import asyncio

            UPSTREAM = ("comfyui.${local.comfyui_ns}.svc.cluster.local", ${local.comfyui_port})

            async def pipe(reader, writer):
                try:
                    while data := await reader.read(65536):
                        writer.write(data)
                        await writer.drain()
                finally:
                    writer.close()

            async def handle(client_reader, client_writer):
                try:
                    up_reader, up_writer = await asyncio.open_connection(*UPSTREAM)
                except OSError:
                    client_writer.close()
                    return
                await asyncio.gather(pipe(client_reader, up_writer), pipe(up_reader, client_writer), return_exceptions=True)

            async def main():
                server = await asyncio.start_server(handle, "127.0.0.1", ${local.comfyui_port})
                async with server:
                    await server.serve_forever()

            asyncio.run(main())
            PY
            python /opt/forward.py &
            exec /opt/proxy/bin/mcp-proxy --host 0.0.0.0 --port ${local.mcp_port["comfyui"]} --pass-environment -- /opt/comfy/bin/comfy-mcp
          EOT
          ]

          env {
            name  = "COMFY_BIN"
            value = "/opt/comfy/bin/comfy"
          }

          # comfy-cli imports GitPython; the slim image has no git binary.
          env {
            name  = "GIT_PYTHON_REFRESH"
            value = "quiet"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# =============================================================================
# k8s-ro — read-only Kubernetes MCP server (containers/kubernetes-mcp-server)
# =============================================================================
# Gives authorized Meridian callers (e.g. daimyo/inquest-planner) read-only
# cluster visibility over pods, logs, events, workloads, Cilium policies, CNPG
# clusters, Daimyo CRs, and Cicada CRs. Defense-in-depth across three layers:
#   1. TOML config: `read_only = true` + `[[denied_resources]]` denying v1/Secret
#   2. Dedicated ClusterRole `k8s-ro-mcp`: get/list/watch ONLY on an explicit
#      safe resource list — zero secrets, zero pods/exec, zero pods/portforward,
#      zero write verbs (note: the `helm` toolset is enabled, while secret-backed
#      Helm releases remain unreadable by design because `secrets` is withheld)
#   3. Pod-scoped CiliumNetworkPolicy: ingress ONLY from Meridian, egress ONLY
#      to kube-apiserver + kube-dns.

resource "kubernetes_service_account_v1" "mcp_k8s_ro" {
  metadata {
    name      = "k8s-ro-mcp"
    namespace = local.mcp_namespace
    labels    = { app = "k8s-ro" }
  }

  automount_service_account_token = true
}

resource "kubernetes_cluster_role_v1" "mcp_k8s_ro" {
  metadata {
    name   = "k8s-ro-mcp"
    labels = { app = "k8s-ro" }
    annotations = {
      "aether.shdr.ch/guardrail" = "read-only cluster observation: zero secrets, zero pods/exec or portforward, zero write verbs"
    }
  }

  # Core objects: explicitly OMITS secrets, pods/exec, pods/portforward,
  # pods/attach, pods/proxy, and serviceaccounts/token.
  rule {
    api_groups = [""]
    resources = [
      "pods",
      "pods/log",
      "events",
      "nodes",
      "namespaces",
      "services",
      "endpoints",
      "configmaps",
      "persistentvolumeclaims",
      "persistentvolumes",
    ]
    verbs = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["events.k8s.io"]
    resources  = ["events"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "replicasets", "statefulsets", "daemonsets"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["batch"]
    resources  = ["jobs", "cronjobs"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingresses", "networkpolicies"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["gateway.networking.k8s.io"]
    resources  = ["httproutes"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["cilium.io"]
    resources  = ["ciliumnetworkpolicies", "ciliumclusterwidenetworkpolicies"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["metrics.k8s.io"]
    resources  = ["nodes", "pods"]
    verbs      = ["get", "list"]
  }

  rule {
    api_groups = ["storage.k8s.io"]
    resources  = ["storageclasses", "volumeattachments", "csinodes"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["coordination.k8s.io"]
    resources  = ["leases"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["policy"]
    resources  = ["poddisruptionbudgets"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["autoscaling"]
    resources  = ["horizontalpodautoscalers"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["postgresql.cnpg.io"]
    resources  = ["clusters", "backups", "scheduledbackups"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["barmancloud.cnpg.io"]
    resources  = ["objectstores"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["aquasecurity.github.io"]
    resources  = ["vulnerabilityreports", "clustervulnerabilityreports", "configauditreports"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["cert-manager.io"]
    resources  = ["certificates", "certificaterequests", "issuers", "clusterissuers"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["snapshot.storage.k8s.io"]
    resources  = ["volumesnapshots", "volumesnapshotcontents", "volumesnapshotclasses"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["wgpolicyk8s.io"]
    resources  = ["policyreports", "clusterpolicyreports"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["reports.kyverno.io"]
    resources  = ["ephemeralreports", "clusterephemeralreports"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["remediation.medik8s.io"]
    resources  = ["nodehealthchecks"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["ceph.rook.io"]
    resources  = ["cephclusters", "cephblockpools", "cephfilesystems", "cephobjectstores"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["daimyo.shdr.ch"]
    resources  = ["agents", "workflows", "schedules"]
    verbs      = ["get", "list", "watch"]
  }

  rule {
    api_groups = ["cicada.shdr.ch"]
    resources  = ["cicadaorgs", "cicadadelegations"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "mcp_k8s_ro" {
  metadata {
    name   = "k8s-ro-mcp"
    labels = { app = "k8s-ro" }
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.mcp_k8s_ro.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.mcp_k8s_ro.metadata[0].name
    namespace = local.mcp_namespace
  }
}

resource "kubernetes_config_map_v1" "mcp_k8s_ro_config" {
  metadata {
    name      = "k8s-ro-config"
    namespace = local.mcp_namespace
    labels    = { app = "k8s-ro" }
  }

  data = {
    "config.toml" = <<-TOML
      port = "${local.mcp_port["k8s-ro"]}"
      bind_address = "0.0.0.0"
      stateless = true
      read_only = true
      toolsets = ["core", "helm"]

      [[denied_resources]]
      group = ""
      version = "v1"
      kind = "Secret"
    TOML
  }
}

# Pod-scoped default-deny policy for k8s-ro: ingress ONLY from Meridian pods
# on its MCP port, and egress ONLY to kube-apiserver and kube-dns (no LAN,
# no internet, no lateral cluster pod access).
resource "kubernetes_manifest" "mcp_k8s_ro_cilium_network" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "k8s-ro"
      namespace = local.mcp_namespace
      labels    = { app = "k8s-ro" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "k8s-ro" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.meridian_namespace
            "app.kubernetes.io/name"      = "meridian"
          }
        }]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["k8s-ro"]), protocol = "TCP" }]
        }]
      }]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        {
          toEntities = ["kube-apiserver"]
          toPorts = [{
            ports = [
              { port = "443", protocol = "TCP" },
              { port = "6443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_k8s_ro" {
  depends_on = [
    kubernetes_cluster_role_binding_v1.mcp_k8s_ro,
    kubernetes_manifest.mcp_k8s_ro_cilium_network,
  ]

  metadata {
    name      = "k8s-ro"
    namespace = local.mcp_namespace
    labels    = { app = "k8s-ro" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "k8s-ro" }
    }

    template {
      metadata {
        labels = { app = "k8s-ro" }
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(jsonencode(kubernetes_config_map_v1.mcp_k8s_ro_config.data))
        }
      }

      spec {
        service_account_name            = kubernetes_service_account_v1.mcp_k8s_ro.metadata[0].name
        automount_service_account_token = true
        enable_service_links            = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "k8s-ro"
          image = local.mcp_k8s_ro_image
          args  = ["--config", "/etc/kubernetes-mcp-server/config.toml"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["k8s-ro"]
            name           = "k8s-ro-mcp"
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/kubernetes-mcp-server"
            read_only  = true
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["k8s-ro"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["k8s-ro"]
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.mcp_k8s_ro_config.metadata[0].name
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "32Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# =============================================================================
# trivy — read-only container image vulnerability scanner (aquasecurity/trivy-mcp)
# =============================================================================
# Gives authorized Meridian callers (Investigator, Builder, Verifier, Decision)
# live container-image CVE scanning without opening registry egress on Builder
# sandboxes. Defense-in-depth across three layers:
#   1. Meridian `only` allowlist: scan_image, findings_list, findings_get,
#      trivy_version (blocks scan_filesystem and scan_repository).
#   2. Hardened non-root pod (65532:65532), readOnlyRootFilesystem, zero
#      Secrets, automountServiceAccountToken = false.
#   3. Pod-scoped CiliumNetworkPolicy: ingress ONLY from Meridian, egress ONLY
#      to kube-dns + public internet TCP/443 (RFC1918, Tailscale, link-local,
#      and all cluster endpoints denied).

resource "kubernetes_manifest" "mcp_trivy_cilium_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "trivy"
      namespace = local.mcp_namespace
      labels    = { app = "trivy" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "trivy" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.meridian_namespace
            "app.kubernetes.io/name"      = "meridian"
          }
        }]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["trivy"]), protocol = "TCP" }]
        }]
      }]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        {
          toCIDRSet = [{
            cidr = "0.0.0.0/0"
            except = [
              "10.0.0.0/8",
              "100.64.0.0/10",
              "169.254.0.0/16",
              "172.16.0.0/12",
              "192.168.0.0/16",
            ]
          }]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_trivy" {
  depends_on = [
    kubernetes_manifest.mcp_trivy_cilium_network,
  ]

  metadata {
    name      = "trivy"
    namespace = local.mcp_namespace
    labels    = { app = "trivy" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "trivy" }
    }

    template {
      metadata {
        labels = { app = "trivy" }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          fs_group        = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        init_container {
          name  = "fetch-trivy-mcp"
          image = local.mcp_ticketmaster_image
          command = ["python", "-c", <<-EOT
            import hashlib, os, platform, shutil, tarfile, urllib.request
            arch = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]
            expected = ${jsonencode(local.mcp_trivy_mcp_sha256)}
            url = "https://github.com/aquasecurity/trivy-mcp/releases/download/v${local.mcp_trivy_mcp_version}/trivy-mcp-linux-" + arch + ".tar.gz"
            archive_path = "/tmp/trivy-mcp.tar.gz"
            digest = hashlib.sha256()
            with urllib.request.urlopen(url, timeout=60) as response, open(archive_path, "wb") as out:
                while chunk := response.read(1024 * 1024):
                    digest.update(chunk)
                    out.write(chunk)
            if digest.hexdigest() != expected[arch]:
                raise RuntimeError("trivy-mcp release checksum mismatch")
            with tarfile.open(archive_path, mode="r:gz") as archive:
                with archive.extractfile("trivy-mcp") as source, open("/opt/bin/trivy-mcp", "wb") as target:
                    shutil.copyfileobj(source, target, 1024 * 1024)
            os.chmod("/opt/bin/trivy-mcp", 0o755)
            os.remove(archive_path)
          EOT
          ]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          volume_mount {
            name       = "bin"
            mount_path = "/opt/bin"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }
        }

        # trivy-mcp passes --skip-update on scan_image; pre-populate the shared
        # cache so the very first scan succeeds immediately.
        init_container {
          name    = "init-trivy-db"
          image   = local.mcp_trivy_image
          command = ["/usr/local/bin/trivy"]
          args    = ["image", "--download-db-only", "--cache-dir", "/cache"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          env {
            name  = "HOME"
            value = "/tmp"
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          env {
            name  = "TRIVY_CACHE_DIR"
            value = "/cache"
          }

          env {
            name  = "TRIVY_NO_PROGRESS"
            value = "true"
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }

        container {
          name    = "trivy"
          image   = local.mcp_trivy_image
          command = ["/opt/bin/trivy-mcp"]
          args = [
            "--transport", "streamable-http",
            "--host", "0.0.0.0",
            "--port", tostring(local.mcp_port["trivy"]),
            "--trivy-binary", "/usr/local/bin/trivy",
          ]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["trivy"]
            name           = "trivy-mcp"
          }

          env {
            name  = "HOME"
            value = "/tmp"
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          env {
            name  = "TRIVY_CACHE_DIR"
            value = "/cache"
          }

          env {
            name  = "TRIVY_IMAGE_SRC"
            value = "remote"
          }

          env {
            name  = "TRIVY_NO_PROGRESS"
            value = "true"
          }

          env {
            name  = "TRIVY_TIMEOUT"
            value = "5m"
          }

          volume_mount {
            name       = "bin"
            mount_path = "/opt/bin"
            read_only  = true
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            tcp_socket {
              port = local.mcp_port["trivy"]
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            tcp_socket {
              port = local.mcp_port["trivy"]
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1000m"
              memory = "2Gi"
            }
          }
        }

        # Refresh the shared vulnerability DB every 6h so --skip-update scans stay current.
        container {
          name    = "db-refresh"
          image   = local.mcp_trivy_image
          command = ["/bin/sh", "-c", "while true; do sleep 21600; /usr/local/bin/trivy image --download-db-only --cache-dir /cache || true; done"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          env {
            name  = "HOME"
            value = "/tmp"
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          env {
            name  = "TRIVY_CACHE_DIR"
            value = "/cache"
          }

          env {
            name  = "TRIVY_NO_PROGRESS"
            value = "true"
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "1Gi"
            }
          }
        }

        volume {
          name = "bin"
          empty_dir {
            size_limit = "512Mi"
          }
        }

        volume {
          name = "cache"
          empty_dir {
            size_limit = "2Gi"
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "1Gi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# =============================================================================
# yuba-ro — read-only Yuba deployment ledger MCP server (so/yuba `yuba mcp`)
# =============================================================================
# Gives authorized Meridian callers (Builder, Decision, Lead, Investigator,
# Verifier, Releaser) live stack status, leases, WIP ownership, resource
# provenance, and run records without handing out AWS credentials or *.tfstate
# access. Defense-in-depth across three layers:
#   1. IAM user `aether-yuba-ro-mcp` (bootstrap/cf/yuba-ro-mcp.yaml):
#      s3:ListBucket (yuba/* prefix only), s3:GetObject on yuba/* ONLY (never
#      *.tfstate), kms:Decrypt scoped to bucket encryption context, zero writes.
#   2. Meridian `only` allowlist: yuba_status, yuba_provenance, yuba_runs
#      (omits yuba_check_branch because the pod has no git clone).
#   3. Hardened non-root pod (65532:65532), readOnlyRootFilesystem, zero K8s
#      API token, pod-scoped CiliumNetworkPolicy (ingress ONLY from Meridian;
#      egress ONLY kube-dns + public internet TCP/443).
#
# Secret `mcp/yuba-ro` is seeded out-of-band by bootstrap/provision-yuba-ro-mcp.sh
# so neither bucket/KMS ARNs nor AWS credentials ever enter this public repo.

resource "kubernetes_config_map_v1" "mcp_yuba_ro_config" {
  metadata {
    name      = "yuba-ro-config"
    namespace = local.mcp_namespace
    labels    = { app = "yuba-ro" }
  }

  data = {
    "yuba.yml" = local.mcp_yuba_ro_config
  }
}

resource "kubernetes_manifest" "mcp_yuba_ro_cilium_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "yuba-ro"
      namespace = local.mcp_namespace
      labels    = { app = "yuba-ro" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "yuba-ro" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.meridian_namespace
            "app.kubernetes.io/name"      = "meridian"
          }
        }]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["yuba-ro"]), protocol = "TCP" }]
        }]
      }]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        {
          toCIDRSet = [{
            cidr = "0.0.0.0/0"
            except = [
              "10.0.0.0/8",
              "100.64.0.0/10",
              "169.254.0.0/16",
              "172.16.0.0/12",
              "192.168.0.0/16",
            ]
          }]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_yuba_ro" {
  depends_on = [
    kubernetes_config_map_v1.mcp_yuba_ro_config,
    kubernetes_manifest.mcp_yuba_ro_cilium_network,
    kubernetes_secret_v1.mcp_gitlab_registry,
  ]

  metadata {
    name      = "yuba-ro"
    namespace = local.mcp_namespace
    labels    = { app = "yuba-ro" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "yuba-ro" }
    }

    template {
      metadata {
        labels = { app = "yuba-ro" }
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(local.mcp_yuba_ro_config)
        }
      }

      spec {
        # The pause process becomes PID 1 and collects orphaned child processes.
        share_process_namespace         = true
        automount_service_account_token = false
        enable_service_links            = false

        node_selector = {
          "kubernetes.io/arch" = "amd64"
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.mcp_gitlab_registry.metadata[0].name
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          fs_group        = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "yuba-ro"
          image             = local.mcp_yuba_ro_image
          image_pull_policy = "IfNotPresent"

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65532
            run_as_group               = 65532
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["yuba-ro"]
            name           = "yuba-ro-mcp"
          }

          env_from {
            secret_ref {
              name = "yuba-ro"
            }
          }

          env {
            name  = "YUBA_CONFIG"
            value = "/etc/yuba/yuba.yml"
          }

          env {
            name  = "HOME"
            value = "/tmp"
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/yuba"
            read_only  = true
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["yuba-ro"]
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["yuba-ro"]
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.mcp_yuba_ro_config.metadata[0].name
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "32Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# =============================================================================
# grafana-ro — read-only Grafana alert rules MCP server (grafana/mcp-grafana)
# =============================================================================
# Gives authorized Meridian callers (Lead, Investigator, Verifier, Releaser)
# read-only access to Grafana-managed alert rules via `alerting_rules_read`
# (/api/v1/provisioning/alert-rules + /api/prometheus/grafana/api/v1/rules).
# Defense-in-depth across four layers:
#   1. Reuses Grafana's existing Viewer-role SA token (`grafana_orion_sa_token`).
#   2. Server flags: `--enabled-tools alerting --disable-write --disable-query
#      --disable-api`, caller bearer token (`MCP_GRAFANA_SERVER_TOKEN`), and
#      explicit `--allowed-hosts`.
#   3. Meridian `only` allowlist: `alerting_rules_read` only.
#   4. Hardened non-root pod (1000:1000), readOnlyRootFilesystem, zero K8s API
#      token, pod-scoped CiliumNetworkPolicy (ingress ONLY from Meridian on
#      8021; egress ONLY kube-dns + home Caddy 10.0.2.2:443).

resource "random_password" "grafana_ro_mcp_token" {
  length  = 40
  special = false
}

# Active rotated token (patch gate blocks in-place replace of random_password).
# Remove unused `grafana_ro_mcp_token` on next manual apply with --allow.
resource "random_password" "grafana_ro_mcp_token_20261227" {
  length  = 40
  special = false
}

resource "kubernetes_manifest" "mcp_grafana_ro_cilium_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "grafana-ro"
      namespace = local.mcp_namespace
      labels    = { app = "grafana-ro" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "grafana-ro" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.meridian_namespace
            "app.kubernetes.io/name"      = "meridian"
          }
        }]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["grafana-ro"]), protocol = "TCP" }]
        }]
      }]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        {
          # Grafana HTTPS (grafana.home.shdr.ch) via the home Caddy front (10.0.2.2).
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_grafana_ro" {
  depends_on = [
    kubernetes_secret_v1.mcp,
    kubernetes_manifest.mcp_grafana_ro_cilium_network,
  ]

  metadata {
    name      = "grafana-ro"
    namespace = local.mcp_namespace
    labels    = { app = "grafana-ro" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "grafana-ro" }
    }

    template {
      metadata {
        labels = { app = "grafana-ro" }
        annotations = {
          "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.mcp["grafana-ro"].data)))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        security_context {
          run_as_non_root = true
          run_as_user     = 1000
          run_as_group    = 1000
          fs_group        = 1000
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "grafana-ro"
          image = local.mcp_grafana_ro_image
          args = [
            "--transport", "streamable-http",
            "--address", "0.0.0.0:${local.mcp_port["grafana-ro"]}",
            "--endpoint-path", "/mcp",
            "--healthz-address", "0.0.0.0:8080",
            "--allowed-hosts", "grafana-ro.${local.mcp_namespace}.svc.cluster.local:${local.mcp_port["grafana-ro"]},grafana-ro.${local.mcp_namespace}.svc.cluster.local,127.0.0.1:${local.mcp_port["grafana-ro"]},localhost:${local.mcp_port["grafana-ro"]}",
            "--enabled-tools", "alerting",
            "--disable-write",
            "--disable-query",
            "--disable-api",
            "--usage-stats", "disabled",
          ]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 1000
            run_as_group               = 1000
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["grafana-ro"]
            name           = "grafana-ro-mcp"
          }

          port {
            container_port = 8080
            name           = "healthz"
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.mcp["grafana-ro"].metadata[0].name
            }
          }

          env {
            name  = "TMPDIR"
            value = "/tmp"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 5
          }

          resources {
            requests = {
              cpu    = "25m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "256Mi"
            }
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "32Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

# =============================================================================
# baku — hardened GPU-enabled headless Blender / Blood MCP server
# =============================================================================
# Runs `so/baku-mcp` (`ba mcp` behind `supergateway@4.2.1`) on
# talos-neo with NVIDIA compute+graphics+utility capabilities (OptiX, EGL, GLX,
# Vulkan ICD, CUDA). Exposes compact tools: ba_run, ba_call, ba_guide, ba_status.
# Defense-in-depth:
#   - Non-root 10001:10001, readOnlyRootFilesystem, capabilities drop ALL,
#     RuntimeDefault seccomp, automountServiceAccountToken = false, zero Secrets.
#   - Pod-scoped CiliumNetworkPolicy: ingress ONLY from Meridian on 8022;
#     egress ONLY to kube-dns (no LAN, internet, cluster pods, or kube-apiserver).
#   - Persistent CephRBD RWO PVC (`baku-state`, 20Gi) for runtime sockets,
#     sessions, workspace, Blood cache, and OptiX/CUDA/GL shader caches so
#     talos-neo's root/imagefs (>70% used) is not pressured.

resource "kubernetes_persistent_volume_claim_v1" "mcp_baku_state" {
  metadata {
    name      = "baku-state"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = {
        storage = "20Gi"
      }
    }
  }
}

resource "kubernetes_manifest" "mcp_baku_cilium_network" {
  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "baku"
      namespace = local.mcp_namespace
      labels    = { app = "baku" }
    }
    spec = {
      endpointSelector = { matchLabels = { app = "baku" } }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.meridian_namespace
            "app.kubernetes.io/name"      = "meridian"
          }
        }]
        toPorts = [{
          ports = [{ port = tostring(local.mcp_port["baku"]), protocol = "TCP" }]
        }]
      }]
      # Air-gapped authoring/render pod: /opt/baku, /opt/blood, and Cycles
      # kernels are baked into the image, so only DNS is permitted outbound.
      egress = [{
        toEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = "kube-system"
            "k8s-app"                     = "kube-dns"
          }
        }]
        toPorts = [{
          ports = [
            { port = "53", protocol = "UDP" },
            { port = "53", protocol = "TCP" },
          ]
        }]
      }]
    }
  }
}

resource "kubernetes_deployment_v1" "mcp_baku" {
  depends_on = [
    kubernetes_manifest.mcp_baku_cilium_network,
    kubernetes_persistent_volume_claim_v1.mcp_baku_state,
    kubernetes_secret_v1.mcp_gitlab_registry,
  ]

  metadata {
    name      = "baku"
    namespace = local.mcp_namespace
    labels    = { app = "baku" }
    annotations = {
      "roller.aether.sh/enabled" = "true"
    }
  }

  spec {
    replicas = 1

    # RWO CephRBD PVC requires Recreate so the old pod detaches before the new one mounts.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = { app = "baku" }
    }

    template {
      metadata {
        labels = { app = "baku" }
      }

      spec {
        # Reap orphaned Blender/render child processes cleanly.
        share_process_namespace         = true
        automount_service_account_token = false
        enable_service_links            = false
        runtime_class_name              = "nvidia"
        node_selector                   = local.gpu_neo_node_selector

        image_pull_secrets {
          name = kubernetes_secret_v1.mcp_gitlab_registry.metadata[0].name
        }

        security_context {
          run_as_non_root        = true
          run_as_user            = 10001
          run_as_group           = 10001
          fs_group               = 10001
          fs_group_change_policy = "OnRootMismatch"
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name              = "baku"
          image             = local.mcp_baku_image
          image_pull_policy = "Always"

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 10001
            run_as_group               = 10001
            capabilities { drop = ["ALL"] }
          }

          port {
            container_port = local.mcp_port["baku"]
            name           = "baku-mcp"
          }

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,graphics,utility"
          }

          env {
            name  = "BAKU_PORT"
            value = tostring(local.mcp_port["baku"])
          }

          env {
            name  = "BAKU_SESSION_TIMEOUT_MS"
            value = "1800000"
          }

          env {
            name  = "HOME"
            value = "/var/lib/baku/home"
          }

          env {
            name  = "XDG_CONFIG_HOME"
            value = "/var/lib/baku/config"
          }

          env {
            name  = "XDG_CACHE_HOME"
            value = "/var/lib/baku/cache"
          }

          env {
            name  = "BAKU_RUNTIME_DIR"
            value = "/var/lib/baku/run"
          }

          env {
            name  = "BAKU_STATE_DIR"
            value = "/var/lib/baku/state"
          }

          env {
            name  = "BAKU_CACHE_DIR"
            value = "/var/lib/baku/cache/baku"
          }

          env {
            name  = "BLOOD_CACHE_DIR"
            value = "/var/lib/baku/blood-cache"
          }

          env {
            name  = "TMPDIR"
            value = "/var/lib/baku/tmp"
          }

          volume_mount {
            name       = "state"
            mount_path = "/var/lib/baku"
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["baku"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            failure_threshold     = 6
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = local.mcp_port["baku"]
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            failure_threshold     = 5
          }

          # Modest RAM request to avoid crowding talos-neo (~79% requested);
          # no CPU limit (matches comfyui.tf / nvidia.tf pattern).
          resources {
            requests = {
              cpu              = "250m"
              memory           = "1Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              memory           = "10Gi"
              "nvidia.com/gpu" = "1"
            }
          }
        }

        volume {
          name = "state"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.mcp_baku_state.metadata[0].name
          }
        }

        # Tiny RAM-backed /tmp for anything ignoring TMPDIR; keeps writes off
        # talos-neo's imagefs (>70% used).
        volume {
          name = "tmp"
          empty_dir {
            medium     = "Memory"
            size_limit = "64Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}
