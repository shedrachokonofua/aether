# =============================================================================
# Metatron — Unified Post-Quantum Security, CBOM, NDR & Patching Control Plane
# =============================================================================
# `so/metatron` owns its container images + OCI Helm chart (`charts/metatron`),
# which renders Deployment/Service/ConfigMap, C1 read-only RBAC, CNPs, Gateway
# API HTTPRoutes + Pop ReferenceGrant, Kyverno Kata CVE-2026-50540 guard,
# self-hosted Interactsh OAST, Recording Proxy, and verification probes.
# `aether` retains ONLY cluster boundary objects: credentials, CNPG DB,
# SeaweedFS S3 bucket, registry pull secrets, runtime secrets, and Helm pin.

locals {
  metatron_release    = "e2980bd352196ef2db1bfdc1f342edc839d9c718"
  metatron_image_repo = "${local.gitlab_registry_host}/so/metatron"
  # so/metatron main 923a3ddc, contains intents 118, 125 and 151. Replace only with a
  # build of so/metatron main that contains this commit. On a merge conflict, keep
  # this digest.
  metatron_image_digest            = "sha256:769ba9c7e8fdf46c67bf9b3fea03dfe50d5e3e447e55fa8421491c04fd293b7a"
  metatron_interactsh_image_digest = "sha256:b635930764c12f106a03cdbf395d32c9425903fa1b4c035dfad7d251edfdcdd6"
  metatron_kali_image_digest       = "sha256:a76d6a363554a89fa376ebf02c1a115dc5d1535d0a66e25c56d7c351a7829dc8"
  metatron_ns                      = local.namespaces["metatron"]
  metatron_probes_ns               = local.namespaces["metatron-probes"]
  metatron_host                    = "metatron.home.shdr.ch"
  metatron_port                    = 8080
  metatron_source_host             = "daimyo-pg-rw.daimyo-system.svc.cluster.local"
  metatron_s3_endpoint             = "https://s3.seaweed.home.shdr.ch"
  metatron_s3_region               = "us-east-1"
  metatron_s3_bucket               = "metatron-artifacts"

  metatron_labels = {
    "app.kubernetes.io/name"       = "metatron"
    "app.kubernetes.io/part-of"    = "metatron"
    "app.kubernetes.io/managed-by" = "opentofu"
  }

  metatron_dockerconfigjson = jsonencode({
    auths = {
      (local.gitlab_registry_host) = {
        username = local.secrets["gitlab.registry_pull_user"]
        password = local.secrets["gitlab.registry_pull_token"]
        auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
      }
    }
  })
}

# --- Generated credentials & OpenBao runtime metadata -------------------------

resource "random_id" "metatron_scan_mac_key" { byte_length = 32 }
resource "random_password" "metatron_db_password" {
  length  = 32
  special = false
}
resource "random_password" "metatron_s3_access_key" {
  length  = 20
  special = false
}
resource "random_password" "metatron_s3_secret_key" {
  length  = 40
  special = false
}
resource "random_password" "metatron_session_secret" {
  length  = 64
  special = false
}
resource "random_password" "metatron_core_ntfy_topic" {
  length  = 32
  special = false
}

resource "vault_kv_secret_v2" "metatron_runtime" {
  mount = "kv"
  name  = "metatron/runtime"
  data_json = jsonencode({
    url            = "https://${local.metatron_host}"
    s3_endpoint    = local.metatron_s3_endpoint
    s3_bucket      = local.metatron_s3_bucket
    s3_access_key  = random_password.metatron_s3_access_key.result
    s3_secret_key  = random_password.metatron_s3_secret_key.result
    oidc_client_id = "metatron"
    ntfy_url       = "https://ntfy.home.shdr.ch"
    ntfy_topic     = random_password.metatron_core_ntfy_topic.result
  })
}

# --- SeaweedFS S3 bucket (PoC traces, proxy receipts, CBOM exports) -----------

resource "terraform_data" "metatron_bucket" {
  triggers_replace = [local.metatron_s3_bucket]
  provisioner "local-exec" {
    command = <<-EOT
      aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
        aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = local.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = local.metatron_s3_region
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.metatron_s3_endpoint
      S3_BUCKET                 = local.metatron_s3_bucket
    }
  }
}

# --- Registry pull secrets, CNPG DB & runtime secret mount --------------------

resource "kubernetes_secret_v1" "metatron_registry" {
  metadata {
    name      = "metatron-registry"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }
  type = "kubernetes.io/dockerconfigjson"
  data = { ".dockerconfigjson" = local.metatron_dockerconfigjson }
}

resource "kubernetes_secret_v1" "metatron_probes_registry" {
  metadata {
    name      = "metatron-registry"
    namespace = local.metatron_probes_ns
    labels    = local.metatron_labels
  }
  type = "kubernetes.io/dockerconfigjson"
  data = { ".dockerconfigjson" = local.metatron_dockerconfigjson }
}

resource "kubernetes_secret_v1" "metatron_db_credentials" {
  metadata {
    name      = "metatron-db-credentials"
    namespace = local.daimyo_ns
    labels    = local.metatron_labels
  }
  type = "kubernetes.io/basic-auth"
  data = { username = "metatron", password = random_password.metatron_db_password.result }
}

resource "kubectl_manifest" "metatron_db" {
  depends_on = [kubernetes_secret_v1.metatron_db_credentials]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata   = { name = "metatron-db", namespace = local.daimyo_ns }
    spec       = { name = "metatron", owner = "metatron", cluster = { name = "daimyo-pg" } }
  })
}

data "vault_kv_secret_v2" "metatron_morpheus" {
  mount = "kv"
  name  = "metatron/morpheus"
}

resource "kubernetes_secret_v1" "metatron_secrets" {
  metadata {
    name      = "metatron-secrets"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }
  type = "Opaque"
  data = merge(
    {
      "postgres_url"        = local.metatron_db_url
      "clickhouse_password" = local.metatron_clickhouse_password
      "scan_mac_key"        = random_id.metatron_scan_mac_key.hex
      "oidc_client_secret"  = local.metatron_oauth_client_secret
      "s3_access_key"       = random_password.metatron_s3_access_key.result
      "s3_secret_key"       = random_password.metatron_s3_secret_key.result
      "session_secret"      = random_password.metatron_session_secret.result
      "interactsh_token"    = random_password.metatron_interactsh_token.result
      "ntfy_token"          = local.id_sec.ntfy_metatron_token
    },
    local.morpheus_in_par_url != "" && local.morpheus_out_par_url != "" ? {
      "morpheus_in_par_url"  = local.morpheus_in_par_url
      "morpheus_out_par_url" = local.morpheus_out_par_url
      "morpheus_mldsa_key"   = data.vault_kv_secret_v2.metatron_morpheus.data["mldsa_private_key"]
    } : {}
  )
}

# Scoped Postgres-only secret for metatron-recording-proxy in metatron-probes
# (zero other Metatron secrets exposed to the probes namespace).
resource "kubernetes_secret_v1" "metatron_recording_proxy_pg" {
  depends_on = [kubectl_manifest.metatron_db]
  metadata {
    name      = "metatron-recording-proxy-pg"
    namespace = local.metatron_probes_ns
    labels = merge(local.metatron_labels, {
      "app.kubernetes.io/name"      = "metatron-recording-proxy"
      "app.kubernetes.io/component" = "recording-proxy"
    })
  }
  type = "Opaque"
  data = {
    "postgres_url" = local.metatron_db_url
  }
}

resource "kubernetes_secret_v1" "metatron_enrichment_secrets" {
  metadata {
    name      = "metatron-enrichment-secrets"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }
  type = "Opaque"
  data = {
    "tailscale_oauth_client_id"     = local.cloud_audit_tailscale_client_id
    "tailscale_oauth_client_secret" = local.cloud_audit_tailscale_client_secret
    "ipinfo_lite_token"             = lookup(local.secrets, "metatron.ipinfo_lite_token", "")
  }
}

# --- Shared aether-nats mTLS identity (24h auto-rotated step-ca cert) --------

resource "kubernetes_config_map_v1" "metatron_step_ca_root" {
  metadata {
    name      = "step-ca-root"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "metatron_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.metatron_ns
    labels    = local.metatron_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "metatron_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.metatron_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.metatron_ns
      labels    = local.metatron_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.metatron_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.metatron_ns
        }
      }
    }
  })
}

# Dedicated 24h auto-rotated mTLS client cert for Metatron's durable JetStream
# pull consumer on Daimyo's `TASKS-personal` stream.
resource "kubectl_manifest" "metatron_nats_cert" {
  depends_on = [kubectl_manifest.metatron_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "metatron-nats-tls"
      namespace = local.metatron_ns
      labels    = local.metatron_labels
    }
    spec = {
      secretName  = "metatron-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "metatron-nats-personal"
      uris       = [local.events_nats_metatron_personal_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# --- OCI Helm Release (`so/metatron` charts/metatron) -------------------------

resource "helm_release" "metatron" {
  depends_on = [
    kubernetes_secret_v1.metatron_secrets,
    kubernetes_secret_v1.metatron_recording_proxy_pg,
    kubernetes_secret_v1.metatron_enrichment_secrets,
    kubernetes_secret_v1.metatron_registry,
    kubernetes_secret_v1.metatron_probes_registry,
    kubernetes_secret_v1.metatron_interactsh_auth,
    kubernetes_secret_v1.metatron_assumed_breach_registry,
    kubernetes_secret_v1.metatron_recording_proxy_auth,
    kubernetes_config_map_v1.metatron_step_ca_root,
    kubectl_manifest.metatron_nats_cert,
    kubectl_manifest.metatron_tailscale_guest_probe_secret,
    kubectl_manifest.metatron_db,
    kubectl_manifest.metatron_pg19,
    kubectl_manifest.metatron_pg19_egress,
    terraform_data.metatron_bucket,
  ]

  name             = "metatron"
  namespace        = local.metatron_ns
  repository       = "oci://${local.gitlab_registry_host}/so/metatron/charts"
  chart            = "metatron"
  version          = "0.1.0-g${local.metatron_release}"
  create_namespace = false
  atomic           = true
  wait             = true
  timeout          = 300

  lifecycle {
    precondition {
      condition     = local.metatron_pg19 == contains(["import", "active"], var.metatron_postgres_phase)
      error_message = "Supply a Metatron digest only for import and active phases."
    }
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.metatron_release))
      error_message = "metatron_release must be the full commit sha so/metatron CI published an OCI chart for."
    }
  }

  values = [yamlencode({
    replicaCount     = local.metatron_paused ? 0 : 1
    image            = { repository = local.metatron_image_repo, tag = local.metatron_image_digest, pullPolicy = "IfNotPresent" }
    imagePullSecrets = [{ name = kubernetes_secret_v1.metatron_registry.metadata[0].name }]
    serviceAccount   = { create = true, name = "metatron", automountServiceAccountToken = true }
    rbac             = { create = true }
    podAnnotations   = { "aether.shdr.ch/secrets-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.metatron_secrets.data))) }
    service          = { type = "ClusterIP", port = local.metatron_port }
    listen           = "0.0.0.0:${local.metatron_port}"
    demoFallback     = false
    publicBaseUrl    = "https://${local.metatron_host}"
    secretVolumeName = kubernetes_secret_v1.metatron_secrets.metadata[0].name
    ingress = {
      httpRoute         = { enabled = true, hostnames = [local.metatron_host] }
      popReferenceGrant = { enabled = true, popNamespace = local.pop_namespace }
    }
    kyverno = { kataCveGuard = { enabled = true } }
    config = {
      postgres   = { enabled = true, urlFile = "/var/run/secrets/metatron/postgres_url", maxConnections = 10 }
      clickhouse = { enabled = true, url = "https://clickhouse.home.shdr.ch", database = "metatron", username = "metatron", passwordFile = "/var/run/secrets/metatron/clickhouse_password" }
      pqcAuth    = { macKeyFile = "/var/run/secrets/metatron/scan_mac_key", maxTokenTtlSecs = 600 }
      ntfy       = { enabled = true, baseUrl = "https://ntfy.home.shdr.ch", topic = nonsensitive(random_password.metatron_core_ntfy_topic.result), tokenFile = "/var/run/secrets/metatron/ntfy_token" }
      cicada     = { enabled = true, baseUrl = "http://cicada.cicada.svc.cluster.local:8080", tokenUrl = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token", clientId = "metatron", clientSecretFile = "/var/run/secrets/metatron/oidc_client_secret", defaultHomeRepo = "so/aether" }
      otel       = { enabled = true, endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/traces", bearerTokenFile = "", tlsEnabled = false }
      interactsh = { enabled = true, baseUrl = "http://interactsh-server.${local.metatron_probes_ns}.svc.cluster.local:8080", domain = local.metatron_oast_host, tokenFile = "/var/run/secrets/metatron/interactsh_token" }
      vantage    = { enabled = true, baseUrl = "http://10.0.2.13:8090", timeoutSecs = 45 }
      morpheus = {
        enabled          = local.morpheus_in_par_url != "" && local.morpheus_out_par_url != ""
        inParUrlFile     = "/var/run/secrets/metatron/morpheus_in_par_url"
        outParUrlFile    = "/var/run/secrets/metatron/morpheus_out_par_url"
        mldsaKeyFile     = "/var/run/secrets/metatron/morpheus_mldsa_key"
        pollIntervalSecs = 300
        manifestTtlSecs  = 7200
        ipv4PortTargets  = ["54.221.83.85"]
        pqTlsTargets     = ["shdr.ch:443", "auth.shdr.ch:443", "nextcloud.shdr.ch:443", "seven30.xyz:443", "attain.ing:443"]
        pqSshTargets     = []
        pqJwksUrls       = ["https://auth.shdr.ch/realms/aether/.well-known/openid-configuration", "https://k8s.seven30.xyz/.well-known/openid-configuration"]
        dnsDomains       = ["shdr.ch", "seven30.xyz", "attain.ing"]
      }
      daimyo = {
        enabled                    = true
        baseUrl                    = "http://${local.daimyo_svc_name}.${local.daimyo_ns}.svc.cluster.local:80"
        org                        = "personal"
        project                    = "metatron"
        approvers                  = ["user:shdrch"]
        defaultBudgetUsd           = 0
        defaultMemberTurnBudgetUsd = 0
        defaultTtl                 = "60m"
        swarmSandboxClass          = "metatron-kali-swarm"
        keycloakTokenUrl           = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
        clientId                   = "metatron"
        clientSecretFile           = "/var/run/secrets/metatron/oidc_client_secret"
      }
      nats = {
        enabled         = true
        url             = local.events_nats_url
        caFile          = "/etc/metatron/nats/ca/ca.crt"
        clientCertFile  = "/etc/metatron/nats/tls/tls.crt"
        clientKeyFile   = "/etc/metatron/nats/tls/tls.key"
        durable         = "metatron-swarms"
        caConfigMapName = kubernetes_config_map_v1.metatron_step_ca_root.metadata[0].name
        tlsSecretName   = "metatron-nats-tls"
      }
    }
    resources = { requests = { cpu = "100m", memory = "256Mi" }, limits = { cpu = "2", memory = "2Gi" } }
    networkPolicy = {
      enabled                = true
      meridianNamespace      = local.meridian_namespace
      daimyoNamespace        = local.daimyo_ns
      eventsNamespace        = local.events_ns
      cicadaNamespace        = local.cicada_ns
      cicadaPort             = local.cicada_port
      observabilityNamespace = "observability"
      allowedTaskNamespaces  = [for org in local.daimyo_cicada_orgs : "${org}-tasks"]
      interactshNamespace    = local.metatron_probes_ns
      egressFqdns            = ["objectstorage.ca-toronto-1.oraclecloud.com", "objectstorage.ca-toronto-1.oci.oraclecloud.com", "yz1sylxll0sf.objectstorage.ca-toronto-1.oci.customer-oci.com"]
    }
    interactsh = {
      enabled          = true
      namespace        = local.metatron_probes_ns
      domain           = local.metatron_oast_host
      loadBalancerIp   = local.metatron_oast_vip
      existingSecret   = kubernetes_secret_v1.metatron_interactsh_auth.metadata[0].name
      armOk            = false
      imagePullSecrets = [{ name = kubernetes_secret_v1.metatron_probes_registry.metadata[0].name }]
      image = {
        repository = "${local.gitlab_registry_host}/so/metatron/interactsh-server"
        tag        = local.metatron_interactsh_image_digest
        pullPolicy = "IfNotPresent"
      }
      networkPolicy = {
        enabled         = true
        dnsAllowedCidrs = ["10.0.2.0/24", "192.168.2.236/32", "192.168.2.237/32"]
      }
      httpRoute = { enabled = true }
    }
    recordingProxy = merge({
      enabled          = true
      namespace        = local.metatron_probes_ns
      imagePullSecrets = [{ name = kubernetes_secret_v1.metatron_probes_registry.metadata[0].name }]
      authSecretName   = kubernetes_secret_v1.metatron_recording_proxy_auth.metadata[0].name
      oidcAuthProfiles = {
        "user-a" = {
          tokenUrl         = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
          clientId         = "metatron-proxy-auth"
          clientSecretFile = "/var/run/secrets/metatron-auth/client_secret"
          username         = "metatron-pentest-a"
          passwordFile     = "/var/run/secrets/metatron-auth/user_a_password"
          scope            = "openid profile email"
          allowedHosts     = ["home.shdr.ch", "*.home.shdr.ch", "auth.shdr.ch", "nextcloud.shdr.ch", "*.seven30.xyz", "*.k8s.seven30.xyz", "*.mars.seven30.xyz"]
          allowedMethods   = ["GET", "HEAD", "OPTIONS", "POST"]
        }
        "user-b" = {
          tokenUrl         = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
          clientId         = "metatron-proxy-auth"
          clientSecretFile = "/var/run/secrets/metatron-auth/client_secret"
          username         = "metatron-pentest-b"
          passwordFile     = "/var/run/secrets/metatron-auth/user_b_password"
          scope            = "openid profile email"
          allowedHosts     = ["home.shdr.ch", "*.home.shdr.ch", "auth.shdr.ch", "nextcloud.shdr.ch", "*.seven30.xyz", "*.k8s.seven30.xyz", "*.mars.seven30.xyz"]
          allowedMethods   = ["GET", "HEAD", "OPTIONS", "POST"]
        }
      }
      networkPolicy = {
        allowedBrowserNamespaces = [local.deskplane_namespace]
      }
      postgres = {
        secretName   = kubernetes_secret_v1.metatron_recording_proxy_pg.metadata[0].name
        secretKey    = "postgres_url"
        namespace    = local.metatron_active ? local.metatron_ns : local.daimyo_ns
        clusterLabel = local.metatron_active ? local.metatron_pg19_cluster : "daimyo-pg"
        port         = 5432
      }
    }, local.metatron_paused ? { replicas = 0 } : {})
    probes = {
      namespace         = local.metatron_probes_ns
      otlpLogsUrl       = local.metatron_otlp_logs_url
      kyvernoRegression = { enabled = true }
      assumedBreach     = { enabled = local.metatron_enable_active_probes, defaultDenyCnp = false, image = { tag = local.metatron_kali_image_digest } }
      tailscaleGuest    = { enabled = local.metatron_enable_active_probes }
    }
    enrichment = {
      enabled            = true
      existingSecretName = kubernetes_secret_v1.metatron_enrichment_secrets.metadata[0].name
      clickhouse         = { url = "https://clickhouse.home.shdr.ch", user = "metatron" }
      networkPolicy      = { enabled = true, clickhouseCidr = "10.0.2.2/32", clickhousePort = "443" }
    }
  })]
}
