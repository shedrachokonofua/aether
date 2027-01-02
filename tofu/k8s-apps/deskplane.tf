# =============================================================================
# Deskplane - Kubernetes-native browser desktop broker
# =============================================================================
# Control-plane image + Helm chart are published by the deskplane repo CI to
# registry.gitlab.home.shdr.ch/so/deskplane on main pushes.
#
# Public URL: https://desk.home.shdr.ch

locals {
  deskplane_namespace  = "deskplane"
  deskplane_host       = "desktop.home.shdr.ch"
  deskplane_public_url = "https://${local.deskplane_host}"
  # af2d4e1f: a Stopped session deletes any Pod it still has (a stale
  # reconcile had recreated Pods of sessions parked by 133c4527), on top of
  # 68b26a6c: the viewer no longer refuses a persistent session past its
  # creation-time status.expiresAt, and every MCP browser action result lists
  # the page's failed requests as http_errors (browser_upload waits up to 2 s
  # for its own). Before that, 133c4527: session lifecycle -- non-persistent sessions are deleted an
  # hour after they stop (sessions.terminalRetentionSeconds), exited Pods of
  # persistent sessions park Stopped instead of Failed, and persistent
  # sessions with a home PVC stop after 4 idle hours
  # (sessions.persistentIdleStopSeconds). Built on 4b722ee4 (Android emulator
  # sessions, deskplane MR !3). The android image is 0112576e (image-only
  # changes on top: the phone's screen alone, no desktop, Android's first boot
  # baked in at build time). The registry keeps a limited number of tags
  # (666c1c2e was dropped on 2026-11-21); pin a chart tag the registry still
  # has. The chart is pinned; the controller/serve and MCP images run :latest
  # and Keel rolls each new digest (deskplane_keel below).
  deskplane_chart_version = "0.1.0-75d21d6d"
  deskplane_image_tag     = "latest"
  # Session Pods are bare Pods: the namespace-tier priority defaults
  # (kyverno.tf) only mutate controller templates, so without this the
  # web engine's pool browsers ran at aether-sandbox (0) and were preempted
  # ~12 times a day. Agent tier may use aether-batch.
  deskplane_session_priority_class = local.aether_priority_classes.batch
  # Daimyo task tokens Deskplane trusts (SPEC "Workload Tokens and Tunnels"):
  # a task's sidecar tunnel grant lets its session load the task's own
  # localhost. With delegation, a task acting for a user (act chain root
  # user:<name>) opens sessions owned by agent:<org>/<project>/<agent> on that
  # user's behalf, so the user can watch them. Same orgs as daimyo.tf's
  # Deskplane MCP egress.
  # A call through Meridian (meridian.tf `deskplane` source) arrives with a
  # token of the caller's own issuer, exchanged for this audience: an agent's
  # from its Daimyo org, as above, and a person's from Keycloak, below.
  deskplane_workload_issuers = concat(
    [for org in local.daimyo_deskplane_orgs : {
      issuer     = "https://daimyo.home.shdr.ch/orgs/${org}"
      audience   = "deskplane"
      delegation = org == "personal"
    }],
    [{
      # Keycloak tokens addressed to Deskplane:
      # - `meridian-exchange`: a person coming through Meridian, holding their
      #   user:<preferred_username> principal.
      # - `cicada`: Cicada's control-plane service account
      #   (`service-account-cicada`) opening ephemeral headless-chromium
      #   sessions for independent design-check without static API tokens.
      # Deskplane requires unique issuer URLs across workloadIssuers, so both
      # clients share the aether realm entry; Orion's exchanged tokens keep to
      # the narrower accessTokens path below.
      issuer         = local.oidc_issuer_url
      audience       = "deskplane"
      principalClaim = "preferred_username"
      clients        = ["meridian-exchange", "cicada"]
    }],
  )
  # CI rebuilds a session image only when images/<name>/** changes and tags
  # it with that pipeline's commit (the push head, not necessarily the commit
  # that touched the image) -- check the registry before bumping.
  deskplane_headless_chromium_tag = "0e7e1daea51d22ea70e8a8dfff0333c90fe57647"
  deskplane_chrome_cdp_tag        = "c0796ff2"
  deskplane_android_tag           = "0112576e"
  deskplane_registry_host         = "registry.gitlab.home.shdr.ch"
  deskplane_registry_user         = local.secrets["gitlab.registry_pull_user"]
  deskplane_registry_pass         = local.secrets["gitlab.registry_pull_token"]
  deskplane_registry_image        = "${local.deskplane_registry_host}/so/deskplane"
  # Session pods: any amd64 node. Pinning the default profile to talos-smith
  # left web-engine browser sessions Pending once smith's memory was fully
  # requested (2026-10-12): the MCP's session registry creates them without a
  # per-session nodeSelector, so the profile alone decides placement.
  deskplane_node_selector = {
    "kubernetes.io/arch" = "amd64"
  }
  # The GPU profile needs smith's GPUs.
  deskplane_gpu_node_selector = {
    "kubernetes.io/hostname" = "talos-smith"
  }
  deskplane_mcp_token   = local.secrets["deskplane.mcp_api_token"]
  deskplane_mcp_llm_key = local.secrets["litellm.virtual_keys.deskplane_mcp"]

  # The rotating SOCKS5 proxy runs on the home gateway VM, which is also the
  # Caddy that fronts s3.seaweed.home.shdr.ch (SeaweedFS S3 + STS).
  deskplane_gateway_vm_ip       = split(":", local.rotating_proxy_addr)[0]
  deskplane_rotating_proxy_port = tonumber(split(":", local.rotating_proxy_addr)[1])
  # Web-engine proxy tier, applied per browser context inside the session
  # pods; proxy=auto retries a blocked page once through the first entry.
  deskplane_web_proxies = [
    {
      name = "aether-rotating"
      url  = "socks5://${local.rotating_proxy_addr}"
    },
    {
      name                = "metatron"
      url                 = "http://metatron-recording-proxy.${local.metatron_probes_ns}.svc.cluster.local:8081"
      ignore_cert_errors  = true
      allow_private_hosts = ["home.shdr.ch", "*.home.shdr.ch", "auth.shdr.ch", "nextcloud.shdr.ch"]
    },
  ]
  # Shedrach's own machines, each running deskplane-device (Deskplane
  # docs/design/devices.md). The daemon dials serve outbound with its token;
  # read it from the deskplane-device-<name> Secret when installing.
  deskplane_devices = {
    "mac-mini" = "Mac mini"
    "macbook"  = "MacBook Pro"
  }
  # Origin allowed to receive Deskplane vault logins for Metatron's synthetic
  # Keycloak test accounts (https://auth.shdr.ch). Pinning strictly to the IdP
  # origin prevents any target app page from requesting Keycloak credentials.
  deskplane_vault_auth_origin = regex("^https?://[^/]+", local.oidc_issuer_url)
}


resource "kubernetes_secret_v1" "deskplane_gitlab_registry" {

  metadata {
    name      = "deskplane-gitlab-registry"
    namespace = local.deskplane_namespace
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.deskplane_registry_host) = {
          username = local.deskplane_registry_user
          password = local.deskplane_registry_pass
          auth     = base64encode("${local.deskplane_registry_user}:${local.deskplane_registry_pass}")
        }
      }
    })
  }
}

resource "kubernetes_secret_v1" "deskplane_oidc" {

  metadata {
    name      = "deskplane-oidc"
    namespace = local.deskplane_namespace
  }

  data = {
    client-secret = local.deskplane_oauth_client_secret
  }

  type = "Opaque"
}

resource "kubernetes_secret_v1" "deskplane_mcp_token" {
  metadata {
    name      = "deskplane-mcp-token"
    namespace = local.deskplane_namespace
  }
  data = {
    token = local.deskplane_mcp_token
  }
  type = "Opaque"
}

# Dedicated scrape API token for orion's answer engine. Path-scoped to
# /api/web (the scrape/map/search/parse surface) so the token cannot drive
# sessions or the admin API. Held in tofu state like orion_session_secret;
# the same value is exported to orion's env secret via orion.tf.
resource "random_password" "deskplane_orion_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "deskplane_orion_token" {
  metadata {
    name      = "deskplane-orion-token"
    namespace = local.deskplane_namespace
  }
  # Key name doubles as the file name in serve's shared api-tokens projected
  # volume, so it must differ from deskplane-mcp-token's "token".
  data = {
    orion-token = random_password.deskplane_orion_token.result
  }
  type = "Opaque"
}

# Dedicated API token for x-bridge (read-only X/Twitter bridge). Path-scoped to
# /api/sessions so it can create and drive its own browser session (including
# the CDP proxy) but not reach the web engine or the admin API. The same value
# is copied into the x-bridge namespace by x_bridge.tf.
resource "random_password" "deskplane_x_bridge_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "deskplane_x_bridge_token" {
  metadata {
    name      = "deskplane-x-bridge-token"
    namespace = local.deskplane_namespace
  }
  # Key name doubles as the file name in serve's shared api-tokens projected
  # volume, so it must be unique across the token Secrets.
  data = {
    x-bridge-token = random_password.deskplane_x_bridge_token.result
  }
  type = "Opaque"
}

# Bearer token /mcp requires (mcp.authTokenSecretRef below), so a caller's
# tool allowlist is enforced: an agent that skips its Daimyo sidecar and
# dials :8100 directly is refused. LiteLLM's gateway and Daimyo's mcp grants
# (OpenBao orgs/<org>/deskplane) send it.
resource "kubernetes_secret_v1" "deskplane_mcp_auth" {
  metadata {
    name      = "deskplane-mcp-auth"
    namespace = local.deskplane_namespace
  }
  data = {
    token = local.deskplane_mcp_auth_token
  }
  type = "Opaque"
}

resource "kubernetes_secret_v1" "deskplane_mcp_llm_key" {
  metadata {
    name      = "deskplane-mcp-llm-key"
    namespace = local.deskplane_namespace
  }
  data = {
    api-key = local.deskplane_mcp_llm_key
  }
  type = "Opaque"
}

resource "random_password" "deskplane_device_token" {
  for_each = local.deskplane_devices
  length   = 48
  special  = false
}

resource "kubernetes_secret_v1" "deskplane_device" {
  for_each = local.deskplane_devices
  metadata {
    name      = "deskplane-device-${each.key}"
    namespace = local.deskplane_namespace
  }
  data = {
    token = random_password.deskplane_device_token[each.key].result
  }
  type = "Opaque"
}

# Fernet key for saved browser profiles (encrypted storage state in the
# object store). Losing it makes existing profiles unreadable, nothing more.
resource "random_bytes" "deskplane_web_profile_key" {
  length = 32
}

# HMAC secret signing monitor/job webhook deliveries.
resource "random_password" "deskplane_web_webhook_secret" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "deskplane_web" {
  metadata {
    name      = "deskplane-web"
    namespace = local.deskplane_namespace
  }
  data = {
    proxies = jsonencode(local.deskplane_web_proxies)
    # Fernet wants URL-safe base64; random_bytes emits the standard alphabet.
    profile-key    = replace(replace(random_bytes.deskplane_web_profile_key.base64, "+", "-"), "/", "_")
    webhook-secret = random_password.deskplane_web_webhook_secret.result
  }
  type = "Opaque"
}

# AES-256-GCM key for the Deskplane browser credential vault
# (DESKPLANE_MCP_VAULT_KEY via mcp.browser.vaultKeySecretRef). Unlike Fernet's
# URL-safe profile-key above, deskplane_mcp/driver/vault.py decodes this key
# with standard base64.b64decode(..., validate=True) and requires 32 raw bytes.
resource "random_bytes" "deskplane_vault_key" {
  length = 32
}

resource "kubernetes_secret_v1" "deskplane_vault" {
  metadata {
    name      = "deskplane-vault"
    namespace = local.deskplane_namespace
  }
  data = {
    "vault-key" = random_bytes.deskplane_vault_key.base64
  }
  type = "Opaque"
}

# Path-scoped API tokens restricted strictly to /api/web/vault so OpenTofu can
# seed synthetic pentest credentials outside LLM context into both the operator
# vault and Metatron's agent-scoped vaults. Never mounted into any agent or
# sandbox workload; GET /api/web/vault returns metadata only.
resource "random_password" "deskplane_vault_seeder_token" {
  length  = 48
  special = false
}

resource "random_password" "deskplane_vault_seeder_metatron_appsec_token" {
  length  = 48
  special = false
}

resource "random_password" "deskplane_vault_seeder_metatron_verifier_token" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "deskplane_vault_seeder_token" {
  metadata {
    name      = "deskplane-vault-seeder-token"
    namespace = local.deskplane_namespace
  }
  # Key name doubles as the file name in serve's shared api-tokens projected
  # volume, so it must be unique across the token Secrets.
  data = {
    vault-seeder-token             = random_password.deskplane_vault_seeder_token.result
    vault-seeder-metatron-appsec   = random_password.deskplane_vault_seeder_metatron_appsec_token.result
    vault-seeder-metatron-verifier = random_password.deskplane_vault_seeder_metatron_verifier_token.result
  }
  type = "Opaque"
}

resource "helm_release" "deskplane" {
  depends_on = [
    kubernetes_secret_v1.deskplane_gitlab_registry,
    kubernetes_secret_v1.deskplane_oidc,
    kubernetes_secret_v1.deskplane_mcp_token,
    kubernetes_secret_v1.deskplane_mcp_auth,
    kubernetes_secret_v1.deskplane_mcp_llm_key,
    kubernetes_secret_v1.deskplane_web,
    kubernetes_secret_v1.deskplane_vault,
    kubernetes_secret_v1.deskplane_vault_seeder_token,
  ]

  name          = "deskplane"
  repository    = "oci://${local.deskplane_registry_host}/so/deskplane"
  chart         = "deskplane"
  namespace     = local.deskplane_namespace
  version       = local.deskplane_chart_version
  wait          = true
  wait_for_jobs = false
  atomic        = true
  timeout       = 900
  max_history   = 5

  values = [yamlencode({
    image = {
      repository = local.deskplane_registry_image
      tag        = local.deskplane_image_tag
      pullPolicy = "Always"
    }

    imagePullSecrets = [{
      name = kubernetes_secret_v1.deskplane_gitlab_registry.metadata[0].name
    }]

    publicURL = local.deskplane_public_url

    # Single sessions block (HCL silently keeps the LAST duplicate key, so
    # never split this): the persisted idle lease is enforced only with the
    # new MCP's durable pool reservations. The quota counts the MCP's own
    # sessions too: the web engine keeps a headless browser resident (plus a
    # headful one once that tier is back on), and every agent run adds its
    # own. The MCP reaps its oldest session on a 409, so a tight quota kills
    # in-flight work.
    sessions = {
      maxPerUser    = 6
      idleLeaseMode = "enforce"
    }

    oidc = {
      issuerURL       = local.oidc_issuer_url
      clientID        = "deskplane"
      existingSecret  = kubernetes_secret_v1.deskplane_oidc.metadata[0].name
      clientSecretKey = "client-secret"
      redirectURL     = "${local.deskplane_public_url}/auth/callback"
      # user:<preferred_username>, the principal Daimyo puts in act (daimyo.tf).
      principal = { claim = "preferred_username", prefix = "user:" }
      # Orion's and Orion Next's exchanged tokens (keycloak.tf
      # orion_deskplane_audience, orion_next_deskplane_audience): status
      # reads and view tickets only.
      accessTokens = { audience = "deskplane", clients = ["orion", "orion-next"] }
    }

    # Only Orion, Orion Next (and Deskplane itself) may frame sessions.
    frameAncestors = ["https://home.shdr.ch", "https://orion-next-pop.pop.home.shdr.ch"]

    gateway = {
      enabled = true
      host    = local.deskplane_host
      parentRef = {
        namespace = "default"
        name      = "main-gateway"
      }
    }

    persistence = {
      storageClassName = local.platform_cfg.storage_class_ceph_rbd
    }

    # (sessions quota lives in the single sessions block above.)

    # v2 egress fences: restricted session pods (headless-chromium, chrome-cdp)
    # get public internet only, and the MCP gets serve, its session control
    # ports, public egress, and the in-cluster peers in mcp.extraEgress.
    networkPolicy = {
      enabled = true
      # The browsers themselves dial the web engine's proxy. The rotating
      # proxy lives on the gateway VM, inside the private ranges the policy
      # otherwise excludes.
      sessionExtraEgress = [
        {
          to    = [{ ipBlock = { cidr = "${local.deskplane_gateway_vm_ip}/32" } }]
          ports = [{ protocol = "TCP", port = local.deskplane_rotating_proxy_port }]
        },
        {
          to = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.metatron_probes_ns } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "metatron-recording-proxy" } }
          }]
          ports = [{ protocol = "TCP", port = 8081 }]
        },
      ]
    }

    # Workload tokens and the loopback-aware proxy their sessions use (only
    # session pods reach deskplane-proxy:8888, per the chart's policy).
    workloadIssuers = local.deskplane_workload_issuers
    serveProxyHost  = "deskplane-proxy.${local.deskplane_namespace}.svc.cluster.local:8888"

    profiles = [
      {
        name = "default"
        resources = {
          requests = {
            cpu    = "200m"
            memory = "1Gi"
          }
          limits = {
            cpu    = "4"
            memory = "8Gi"
          }
        }
        nodeSelector      = local.deskplane_node_selector
        priorityClassName = local.deskplane_session_priority_class
      },
      {
        name              = "gpu"
        runtimeClassName  = "nvidia"
        priorityClassName = local.deskplane_session_priority_class
        resources = {
          requests = {
            cpu              = "200m"
            memory           = "1Gi"
            "nvidia.com/gpu" = "1"
          }
          limits = {
            cpu              = "4"
            memory           = "8Gi"
            "nvidia.com/gpu" = "1"
          }
        }
        nodeSelector = local.deskplane_gpu_node_selector
        tolerations = [
          {
            key      = "nvidia.com/gpu"
            operator = "Exists"
            effect   = "NoSchedule"
          }
        ]
      },
      {
        # Android emulator sessions (the "android" image pins this profile).
        # devic.es/kvm comes from the device plugin at the end of this file.
        # With the 2 GiB guest and no desktop (android 1560979f), the pod held
        # 3.6 GiB anonymous memory after boot on talos-neo, 3.6 GiB of it
        # QEMU (2026-11-24). amd64 memory requests run at 92-98%, so the
        # request is 4Gi and the 8Gi limit absorbs spikes. The CPU limit keeps
        # an emulator on a control-plane node from starving etcd.
        name              = "kvm"
        priorityClassName = local.deskplane_session_priority_class
        resources = {
          requests = {
            cpu            = "2"
            memory         = "4Gi"
            "devic.es/kvm" = "1"
          }
          limits = {
            cpu            = "6"
            memory         = "8Gi"
            "devic.es/kvm" = "1"
          }
        }
        nodeSelector = local.deskplane_node_selector
      }
    ]

    catalog = {
      images = [
        {
          name        = "chrome", displayName = "Chrome", image = "kasmweb/chrome:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "firefox", displayName = "Firefox", image = "kasmweb/firefox:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "brave", displayName = "Brave", image = "kasmweb/brave:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "kali", displayName = "Kali Linux", image = "kasmweb/core-kali-rolling:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "tor", displayName = "Tor Browser", image = "kasmweb/tor-browser:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "terminal", displayName = "Terminal", image = "kasmweb/desktop:1.17.0"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "dosbox-x", displayName = "DOS (DOSBox-X)", image = "${local.deskplane_registry_image}/dosbox-x-kasm:latest"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
        },
        {
          name        = "win9x", displayName = "Windows 95 / 98", image = "${local.deskplane_registry_image}/win9x-qemu-kasm:latest"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1", WIN9X_DISK_URL = "", WIN9X_DISK_SHA256 = "" }
        },
        {
          name        = "cua-ubuntu", displayName = "Computer-Use Desktop", image = "${local.deskplane_registry_image}/cua-ubuntu-kasm:ceb78035"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true, controlPort = 8000 }
          persistence = { defaultMountPath = "/home/kasm-user" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
          resources   = { requests = { memory = "3Gi" } }
        },
        {
          # Headless Chromium: the web engine's browser pool and browser-only
          # agent tasks. Text perception over CDP, no desktop, boots in
          # seconds. The controller TCP-probes the controlPort, and CDP on 9222
          # is the control endpoint itself.
          name  = "headless-chromium", displayName = "Headless Browser"
          image = "${local.deskplane_registry_image}/headless-chromium:${local.deskplane_headless_chromium_tag}"
          runtime = {
            type        = "cdp"
            port        = 9222
            scheme      = "http"
            controlPort = 9222
          }
          network   = { egress = "restricted" }
          resources = { requests = { memory = "1Gi" } }
        },
        {
          name  = "headless-chromium-tunnel", displayName = "Headless Browser (workload tunnel)"
          image = "${local.deskplane_registry_image}/headless-chromium:${local.deskplane_headless_chromium_tag}"
          runtime = {
            type        = "cdp"
            port        = 9222
            scheme      = "http"
            controlPort = 9222
          }
          network   = { egress = "tunnel" }
          resources = { requests = { memory = "1Gi" } }
        },
        {
          # Headful Chrome: KasmVNC for a human, CDP for automation. The web
          # engine's headful escalation tier and human-unblock handoff, and
          # the Browser Sandbox for logged-in profiles.
          name        = "chrome-cdp", displayName = "Chrome (agent-controllable)"
          image       = "${local.deskplane_registry_image}/chrome-cdp:${local.deskplane_chrome_cdp_tag}"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true, controlPort = 9222, cdp = true }
          persistence = { defaultMountPath = "/home/kasm-user" }
          network     = { egress = "restricted" }
          environment = { KASM_SVC_AUDIO = "1", KASM_SVC_UPLOADS = "1" }
          resources   = { requests = { memory = "1536Mi" } }
        },
        {
          # Android emulator (x86_64 Google Play image under KVM) on KasmVNC:
          # humans watch/take over at /s/<session>, agents drive it over adb
          # (controlPort 5038, published once Android has booted).
          name        = "android", displayName = "Android"
          image       = "${local.deskplane_registry_image}/android-emulator-kasm:${local.deskplane_android_tag}"
          profileRef  = "kvm"
          runtime     = { type = "kasmvnc", port = 6901, scheme = "https", passwordEnv = "VNC_PW", skipTLSVerify = true, controlPort = 5038 }
          persistence = { defaultMountPath = "/home/kasm-user" }
          network     = { egress = "restricted" }
        },
      ]
    }

    apiTokensSecretRef = [
      {
        name     = kubernetes_secret_v1.deskplane_mcp_token.metadata[0].name
        key      = "token"
        subject  = "svc:deskplane-mcp"
        username = "deskplane-mcp"
      },
      {
        name                = kubernetes_secret_v1.deskplane_orion_token.metadata[0].name
        key                 = "orion-token"
        subject             = "svc:orion"
        username            = "orion"
        allowedPathPrefixes = ["/api/web"]
      },
      {
        name                = kubernetes_secret_v1.deskplane_x_bridge_token.metadata[0].name
        key                 = "x-bridge-token"
        subject             = "svc:x-bridge"
        username            = "x-bridge"
        allowedPathPrefixes = ["/api/sessions"]
      },
      {
        name                = kubernetes_secret_v1.deskplane_vault_seeder_token.metadata[0].name
        key                 = "vault-seeder-token"
        subject             = "svc:deskplane-vault-seeder"
        username            = "shdrch"
        allowedPathPrefixes = ["/api/web/vault"]
      },
      {
        name                = kubernetes_secret_v1.deskplane_vault_seeder_token.metadata[0].name
        key                 = "vault-seeder-metatron-appsec"
        subject             = "agent:personal/metatron/metatron-appsec"
        username            = ""
        allowedPathPrefixes = ["/api/web/vault"]
      },
      {
        name                = kubernetes_secret_v1.deskplane_vault_seeder_token.metadata[0].name
        key                 = "vault-seeder-metatron-verifier"
        subject             = "agent:personal/metatron/metatron-verifier"
        username            = ""
        allowedPathPrefixes = ["/api/web/vault"]
      }
    ]

    # The operator may watch any session through /s/* -- including the ones
    # the MCP service creates for agent runs, which is what the task page's
    # live stage embeds. Referenced from the Keycloak resource so the subject
    # can never drift from the actual user id.
    adminSubjects = [local.operator_oidc_subject]

    # Devices are usable by their owner and by agents acting for the owner
    # (Daimyo delegation tokens through deskplane-mcp's device_* tools).
    devices = [for name, display in local.deskplane_devices : {
      name           = name
      displayName    = display
      owner          = "user:shdrch"
      tokenSecretRef = { name = kubernetes_secret_v1.deskplane_device[name].metadata[0].name, key = "token" }
    }]

    mcp = {
      enabled = true
      resources = {
        requests = { cpu = "100m" }
      }
      # CI path-filters build:image:mcp to mcp/**, so mcp:latest only advances
      # on commits that touch the MCP; Keel rolls it then (deskplane_keel).
      image = {
        repository = "${local.deskplane_registry_image}/mcp"
        tag        = "latest"
      }
      # The web/vault secrets reach the MCP as env vars, which only load at pod
      # start; these labels roll the pod when proxies or the vault key rotate.
      podLabels = {
        "aether.shdr.ch/web-proxies" = substr(sha256(jsonencode(local.deskplane_web_proxies)), 0, 16)
        "aether.shdr.ch/vault-key"   = substr(nonsensitive(sha256(random_bytes.deskplane_vault_key.base64)), 0, 16)
      }
      nodeSelector = {
        "kubernetes.io/arch" = "amd64"
      }
      env = {
        DESKPLANE_API_URL               = "http://deskplane.deskplane.svc.cluster.local"
        DESKPLANE_PUBLIC_URL            = local.deskplane_public_url
        DESKPLANE_POP_DOMAIN            = "pop.home.shdr.ch"
        DESKPLANE_MCP_IMAGE_REF         = "cua-ubuntu"
        DESKPLANE_MCP_BROWSER_IMAGE_REF = "headless-chromium"
        # Opt-in watchable browsers (open_session kind=browser watch=true,
        # run/start_browser_task watch=true) and delegated callers' human
        # handoff pages: headful Chrome on KasmVNC.
        DESKPLANE_MCP_WATCH_BROWSER_IMAGE_REF = "chrome-cdp"
        # open_session kind=phone: the Android emulator image.
        DESKPLANE_MCP_PHONE_IMAGE_REF = "android"
        # A model id exactly as the LiteLLM proxy exposes it: deskplane-mcp
        # drives the chat API directly, so no "openai/" litellm-SDK prefix.
        # The web engine's LLM calls (json/summary/extract) use it too.
        # moira/computer-use (moira/tiers.yaml): terra, then gemini-4-hydrogen,
        # then self-hosted qwen3.8-flash-next, skipping any member out of quota.
        # Terra is operator-selected; Hydrogen replaced the benchmarked Gemini
        # 3.8 Flash without its own computer-use benchmark.
        DESKPLANE_MCP_MODEL           = "moira/computer-use"
        DESKPLANE_MCP_OPENAI_BASE_URL = "http://litellm.litellm.svc.cluster.local:4000/v1"
        DESKPLANE_MCP_PORT            = "8100"
        # Daimyo task tokens; Deskplane calls carry the caller's own token.
        DESKPLANE_MCP_WORKLOAD_ISSUERS = jsonencode(local.deskplane_workload_issuers)
        # 40 was tuned when every long run was doomed by the stale-screenshot
        # bug, so raising it only bought more flailing. With the settle delay
        # and the agent's carried-forward memory a real multi-page flow makes
        # steady progress and now needs the room: the ServiceOntario booking
        # flow reaches its blocking step around turn 40.
        DESKPLANE_MCP_MAX_TURNS = "80"

        # Flight recorder. Every agent run is written out as a task: the
        # prompt, a frame and the agent's own reasoning per turn, and the
        # final answer. Until this existed a failed run left nothing behind
        # to look at once it ended.
        #
        # Credentials are keyless: the pod exchanges its projected
        # ServiceAccount token for short-lived credentials via SeaweedFS STS,
        # so nothing here is a key and there is no secret to rotate. The
        # role's trust policy pins this pod's ServiceAccount.
        DESKPLANE_MCP_TRACE_S3_ENDPOINT = "https://s3.seaweed.home.shdr.ch"
        DESKPLANE_MCP_TRACE_S3_BUCKET   = "deskplane-traces"
        DESKPLANE_MCP_TRACE_S3_ROLE_ARN = "arn:aws:iam::000000000000:role/DeskplaneTraceWriter"
      }
      apiTokenSecretRef = {
        name = kubernetes_secret_v1.deskplane_mcp_token.metadata[0].name
        key  = "token"
      }
      authTokenSecretRef = {
        name = kubernetes_secret_v1.deskplane_mcp_auth.metadata[0].name
        key  = "token"
      }
      openaiApiKeySecretRef = {
        name = kubernetes_secret_v1.deskplane_mcp_llm_key.metadata[0].name
        key  = "api-key"
      }
      # 8000 = computer-server (cua-ubuntu), 9222 = CDP (headless-chromium,
      # chrome-cdp), 5038 = adb (android); the chart's policies admit the MCP
      # to exactly these.
      controlPorts = [8000, 9222, 5038]

      # Browser driver guardrails + AES-256-GCM secretless credential vault
      # (renders DESKPLANE_MCP_VAULT_KEY from deskplane-vault/vault-key).
      browser = {
        contentBoundaries = true
        vaultKeySecretRef = {
          name = kubernetes_secret_v1.deskplane_vault.metadata[0].name
          key  = "vault-key"
        }
      }

      # Web data engine: scrape/crawl/map/search/extract/interact/monitors.
      # Jobs, monitors and profiles persist in the trace bucket (prefix
      # tasks-web) through the same STS identity as the flight recorder.
      web = {
        enabled         = true
        searxngURL      = "http://${kubernetes_service_v1.searxng.metadata[0].name}.${local.searxng_ns}.svc.cluster.local:${local.searxng_port}"
        headfulImageRef = "chrome-cdp"
        headfulPoolSize = 1
        defaultTimezone = "America/Toronto"
        # Internal LAN targets are allowlisted strictly per-proxy on `metatron`
        # in local.deskplane_web_proxies so unproxied/general browsing keeps the
        # default SSRF fence.
        proxiesSecretRef = {
          name = kubernetes_secret_v1.deskplane_web.metadata[0].name
          key  = "proxies"
        }
        profileKeySecretRef = {
          name = kubernetes_secret_v1.deskplane_web.metadata[0].name
          key  = "profile-key"
        }
        webhookSecretRef = {
          name = kubernetes_secret_v1.deskplane_web.metadata[0].name
          key  = "webhook-secret"
        }
      }

      # OTLP/HTTP traces (web.scrape, web.browser_attempt, llm.*, cdp.call)
      # into the node-local collector's traces pipeline -> Tempo.
      otel = {
        endpoint = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4318"
      }

      # MCP :8100 callers besides deskplane-serve: LiteLLM's MCP gateway,
      # Meridian (meridian.tf `deskplane` source) and the cluster collector's
      # /metrics scrape (otel_collector.tf).
      ingressFrom = [
        {
          namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.litellm_ns } }
        },
        {
          namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.meridian_namespace } }
        },
        {
          namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.namespaces["observability"] } }
          podSelector       = { matchLabels = { "app.kubernetes.io/instance" = "otel-cluster" } }
        },
      ]

      # In-cluster and gateway-VM peers the public-egress policy's private-CIDR
      # exclusion would otherwise cut: the LLM gateway, SearXNG, the OTLP
      # collector, and SeaweedFS S3/STS behind Caddy on the gateway VM.
      extraEgress = [
        {
          to    = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.litellm_ns } } }]
          ports = [{ protocol = "TCP", port = local.litellm_port }]
        },
        {
          to    = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.searxng_ns } } }]
          ports = [{ protocol = "TCP", port = local.searxng_port }]
        },
        {
          to = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.namespaces["observability"] } }
            podSelector       = { matchLabels = { "app.kubernetes.io/instance" = "otel-daemonset" } }
          }]
          ports = [{ protocol = "TCP", port = 4318 }]
        },
        {
          to    = [{ ipBlock = { cidr = "${local.deskplane_gateway_vm_ip}/32" } }]
          ports = [{ protocol = "TCP", port = 443 }]
        },
        {
          to = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.metatron_probes_ns } }
            podSelector       = { matchLabels = { "app.kubernetes.io/name" = "metatron-recording-proxy" } }
          }]
          ports = [{ protocol = "TCP", port = 8081 }]
        },
      ]
    }
  })]
}

# Seed Metatron's synthetic zero-role Keycloak accounts into Deskplane's
# secretless credential vault over the authenticated HTTP route (/api/web/vault)
# so browser_login("metatron-pentest-a"|"metatron-pentest-b") authenticates
# delegated pentest browser sessions without passwords ever entering LLM context,
# Terraform outputs, process argv, or logs.
resource "terraform_data" "deskplane_vault_seed_metatron_pentest" {
  depends_on = [helm_release.deskplane]

  triggers_replace = [
    sha256(random_bytes.deskplane_vault_key.base64),
    sha256(local.metatron_pentest_user_a_password),
    sha256(local.metatron_pentest_user_b_password),
    local.deskplane_vault_auth_origin,
    "metatron-pentest-vault-v2",
  ]

  provisioner "local-exec" {
    # Pure POSIX sh + curl (no python3/jq dependency on management-stack).
    command = <<-EOT
      set -eu
      url="$${DESKPLANE_URL%/}/api/web/vault"
      cfg="$(mktemp "$${TMPDIR:-/tmp}/dp-vault.XXXXXX")"
      trap 'rm -f "$cfg"' EXIT INT TERM
      chmod 600 "$cfg"

      seed_entry() {
        owner_label="$1"
        name="$2"
        payload="$3"
        last_status="unknown"
        attempt=1
        while [ "$attempt" -le 5 ]; do
          rc=0
          http_code=""
          http_code="$(printf '%s' "$payload" | curl -sS -o /dev/null -w '%%{http_code}' \
            -X POST \
            -K "$cfg" \
            -H 'Content-Type: application/json' \
            --data-binary @- \
            "$url")" || rc=$?
          if [ "$rc" -eq 0 ] && { [ "$http_code" = "200" ] || [ "$http_code" = "201" ]; }; then
            printf 'seeded deskplane vault entry [%s]: %s (http %s)\n' "$owner_label" "$name" "$http_code"
            return 0
          fi
          last_status="curl rc=$rc http=$${http_code:-none}"
          sleep $((attempt * 2))
          attempt=$((attempt + 1))
        done
        printf 'failed to seed deskplane vault entry [%s] %s (%s)\n' "$owner_label" "$name" "$last_status" >&2
        return 1
      }

      seed_owner() {
        owner_label="$1"
        token="$2"
        printf 'header = "Authorization: Bearer %s"\n' "$token" > "$cfg"
        seed_entry "$owner_label" "metatron-pentest-a" "$VAULT_PAYLOAD_A"
        seed_entry "$owner_label" "metatron-pentest-b" "$VAULT_PAYLOAD_B"
      }

      seed_owner "user:shdrch" "$VAULT_TOKEN"
      seed_owner "agent:personal/metatron/metatron-appsec" "$VAULT_TOKEN_APPSEC"
      seed_owner "agent:personal/metatron/metatron-verifier" "$VAULT_TOKEN_VERIFIER"
    EOT
    environment = {
      DESKPLANE_URL        = local.deskplane_public_url
      VAULT_TOKEN          = random_password.deskplane_vault_seeder_token.result
      VAULT_TOKEN_APPSEC   = random_password.deskplane_vault_seeder_metatron_appsec_token.result
      VAULT_TOKEN_VERIFIER = random_password.deskplane_vault_seeder_metatron_verifier_token.result
      VAULT_PAYLOAD_A = jsonencode({
        name        = "metatron-pentest-a"
        url_pattern = local.deskplane_vault_auth_origin
        username    = "metatron-pentest-a"
        password    = local.metatron_pentest_user_a_password
      })
      VAULT_PAYLOAD_B = jsonencode({
        name        = "metatron-pentest-b"
        url_pattern = local.deskplane_vault_auth_origin
        username    = "metatron-pentest-b"
        password    = local.metatron_pentest_user_b_password
      })
    }
  }
}

# The chart's session-isolation policy admits deskplane-serve to session pods
# only on the desktop ports (6901/3001), but serve also dials the control port:
# the Browser Sandbox CDP proxy (/api/sessions/{n}/cdp) and the /s/* watch
# proxy for runtime.type=cdp images both go to 9222. NetworkPolicies are
# additive, so this restores exactly that path. Created after the release so
# session pods never sit behind this rule alone.
resource "kubernetes_manifest" "deskplane_serve_session_control" {
  depends_on = [helm_release.deskplane]

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "deskplane-serve-session-control"
      namespace = local.deskplane_namespace
    }
    spec = {
      podSelector = {
        matchLabels = {
          "app.kubernetes.io/name"      = "deskplane"
          "app.kubernetes.io/component" = "session"
        }
      }
      policyTypes = ["Ingress"]
      ingress = [{
        from = [{
          podSelector = {
            matchLabels = {
              "app.kubernetes.io/name"      = "deskplane"
              "app.kubernetes.io/component" = "serve"
            }
          }
        }]
        ports = [{ protocol = "TCP", port = 9222 }]
      }]
    }
  }
}

# Restricted and tunnel browser session pods (headless-chromium,
# headless-chromium-tunnel, chrome-cdp) exclude private CIDRs or all direct
# egress in deskplane-session-egress / deskplane-session-tunnel-egress, which
# blocks *.pop.home.shdr.ch behind the home Caddy front (10.0.2.2:443). This
# additive Cilium policy opens 10.0.2.2:443 strictly for TLS SNI
# `*.pop.home.shdr.ch` so Cicada's design-check and agent browser tools can
# load private Pop previews without exposing any other LAN vhost.
resource "kubernetes_manifest" "deskplane_session_pop_egress" {
  depends_on = [helm_release.deskplane]
  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "deskplane-session-pop-egress"
      namespace = local.deskplane_namespace
    }
    spec = {
      endpointSelector = {
        matchExpressions = [{
          key      = "k8s:deskplane.io/egress"
          operator = "In"
          values   = ["restricted", "tunnel"]
        }]
      }
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egress = [{
        toCIDR = ["${local.deskplane_gateway_vm_ip}/32"]
        toPorts = [{
          serverNames = ["*.pop.home.shdr.ch"]
          ports       = [{ port = "443", protocol = "TCP" }]
        }]
      }]
    }
  }
}

# Keel opt-in for the chart-produced Deployments (controller + serve run the
# so/deskplane image, mcp runs so/deskplane/mcp; all on :latest). The chart
# exposes no annotation/label passthrough, so
# attach keel.sh/* config to the live Deployment metadata via server-side apply.
# The field manager owns only these keys, so Keel's keel.sh/update-time +
# kubernetes.io/change-cause writes never fight tofu. Registry auth reuses the
# chart's imagePullSecret.
resource "kubernetes_annotations" "deskplane_keel" {
  for_each = toset(["deskplane-controller", "deskplane-serve", "deskplane-mcp"])

  depends_on = [helm_release.deskplane]

  api_version = "apps/v1"
  kind        = "Deployment"

  metadata {
    name      = each.value
    namespace = local.deskplane_namespace
  }

  annotations = {
    "roller.aether.sh/enabled" = "true"
  }

  field_manager = "keel-optin"
  force         = true
}

# =============================================================================
# KVM device plugin — /dev/kvm for VM-backed sessions (the Android emulator)
# =============================================================================
# generic-device-plugin advertises /dev/kvm and /dev/net/tun as schedulable
# extended resources (devic.es/kvm, devic.es/net-tun) so VM-backed session pods
# can request hardware virtualization WITHOUT privileged or hostPath /dev in the
# session pod. The plugin itself must run privileged to register with the kubelet
# device-plugin socket, so it lives in kube-system (no PSA enforce) rather than
# the baseline-enforced deskplane namespace. Every amd64 Talos node is a
# Proxmox VM with CPU type host, so each exposes nested KVM; /dev/kvm is
# shared, and count caps the KVM sessions one node accepts.
resource "kubectl_manifest" "deskplane_kvm_device_plugin" {
  yaml_body = <<-YAML
    apiVersion: apps/v1
    kind: DaemonSet
    metadata:
      name: generic-device-plugin
      namespace: kube-system
      labels:
        app.kubernetes.io/name: generic-device-plugin
        app.kubernetes.io/managed-by: OpenTofu
    spec:
      selector:
        matchLabels:
          app.kubernetes.io/name: generic-device-plugin
      updateStrategy:
        type: RollingUpdate
      template:
        metadata:
          labels:
            app.kubernetes.io/name: generic-device-plugin
        spec:
          priorityClassName: system-node-critical
          nodeSelector:
            kubernetes.io/arch: amd64
          containers:
            - name: generic-device-plugin
              image: ghcr.io/squat/generic-device-plugin@sha256:dc192e164c69b03f156765793a1be62ca437709ae477b27ca7d8f3dcf5021576
              args:
                - --device
                - '{"name":"kvm","groups":[{"count":4,"paths":[{"path":"/dev/kvm"}]}]}'
                - --device
                - '{"name":"net-tun","groups":[{"paths":[{"path":"/dev/net/tun"}]}]}'
              resources:
                requests:
                  cpu: 50m
                  memory: 10Mi
                limits:
                  cpu: 50m
                  memory: 20Mi
              ports:
                - containerPort: 8080
                  name: http
              securityContext:
                privileged: true
              volumeMounts:
                - name: device-plugin
                  mountPath: /var/lib/kubelet/device-plugins
                - name: dev
                  mountPath: /dev
          volumes:
            - name: device-plugin
              hostPath:
                path: /var/lib/kubelet/device-plugins
            - name: dev
              hostPath:
                path: /dev
  YAML
}

# Pre-pull the android session image (5.2 GB compressed, Android's first boot
# included). With it cached on talos-neo a session's pod went from created to
# Ready in 44 s (2026-11-24); an uncached node
# pulls first. The pod sleeps in that image so kubelet image GC keeps it; a
# new tag rolls the DaemonSet and pulls again. Only talos-neo: its imagefs is
# 272 GB, the other amd64 nodes' 135 GB. On smith, with the earlier 5.7 GB
# image cached, the nightly siren/lute-backup job (51 GB of ephemeral
# storage) left 18.8 GB free and the node went into DiskPressure
# (2026-11-24); niobe and trinity had 24-27 GB free.
resource "kubectl_manifest" "deskplane_android_prepull" {
  yaml_body = <<-YAML
    apiVersion: apps/v1
    kind: DaemonSet
    metadata:
      name: deskplane-android-prepull
      namespace: ${local.deskplane_namespace}
      labels:
        app.kubernetes.io/name: deskplane-android-prepull
        app.kubernetes.io/managed-by: OpenTofu
    spec:
      selector:
        matchLabels:
          app.kubernetes.io/name: deskplane-android-prepull
      template:
        metadata:
          labels:
            app.kubernetes.io/name: deskplane-android-prepull
        spec:
          priorityClassName: ${local.aether_priority_classes.batch}
          automountServiceAccountToken: false
          terminationGracePeriodSeconds: 1
          imagePullSecrets:
            - name: ${kubernetes_secret_v1.deskplane_gitlab_registry.metadata[0].name}
          affinity:
            nodeAffinity:
              requiredDuringSchedulingIgnoredDuringExecution:
                nodeSelectorTerms:
                  - matchExpressions:
                      - key: kubernetes.io/hostname
                        operator: In
                        values: [talos-neo]
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: android
              image: ${local.deskplane_registry_image}/android-emulator-kasm:${local.deskplane_android_tag}
              imagePullPolicy: IfNotPresent
              command: ["/bin/sleep", "infinity"]
              resources:
                requests:
                  cpu: 1m
                  memory: 4Mi
                limits:
                  cpu: 50m
                  memory: 16Mi
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: [ALL]
  YAML
}

# Pre-pull the headless-chromium image (~410 MB) on all amd64 nodes so
# on-demand browser sandboxes (open_browser_sandbox) and pool replacements
# cold-boot in ~4 s instead of hitting Deskplane MCP's 180 s READY_TIMEOUT
# during image-pull contention (2026-12-15: hdkivtdm took 5m32s pulling on
# talos-smith behind midnight CronJobs). Not a warm browser pool: each pod
# only sleeps with 4 MiB RAM to pin the image layers against kubelet GC.
resource "kubectl_manifest" "deskplane_headless_chromium_prepull" {
  yaml_body = <<-YAML
    apiVersion: apps/v1
    kind: DaemonSet
    metadata:
      name: deskplane-headless-chromium-prepull
      namespace: ${local.deskplane_namespace}
      labels:
        app.kubernetes.io/name: deskplane-headless-chromium-prepull
        app.kubernetes.io/managed-by: OpenTofu
    spec:
      # Cache-only sleepers serve no traffic. An offline node must not block other pulls.
      updateStrategy:
        type: RollingUpdate
        rollingUpdate:
          maxUnavailable: "100%"
      selector:
        matchLabels:
          app.kubernetes.io/name: deskplane-headless-chromium-prepull
      template:
        metadata:
          labels:
            app.kubernetes.io/name: deskplane-headless-chromium-prepull
        spec:
          priorityClassName: ${local.aether_priority_classes.batch}
          automountServiceAccountToken: false
          terminationGracePeriodSeconds: 1
          imagePullSecrets:
            - name: ${kubernetes_secret_v1.deskplane_gitlab_registry.metadata[0].name}
          nodeSelector:
            kubernetes.io/arch: amd64
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: headless-chromium
              image: ${local.deskplane_registry_image}/headless-chromium:${local.deskplane_headless_chromium_tag}
              imagePullPolicy: IfNotPresent
              command: ["/bin/sleep", "infinity"]
              resources:
                requests:
                  cpu: 1m
                  memory: 4Mi
                limits:
                  cpu: 50m
                  memory: 16Mi
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: [ALL]
  YAML
}
