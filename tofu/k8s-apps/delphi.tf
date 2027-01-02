# =============================================================================
# Delphi — Unified Aether Search, Agent RAG, Associative Graph & Recommend
# =============================================================================
# Sibling repo /Users/shdrch/projects/delphi
# (ssh://git@ssh.gitlab.home.shdr.ch:2222/so/delphi.git) owns the Go server,
# embedded Playground/Eval UI, custom PG 18 image (pgvector + pg_textsearch
# 1.6.1), Helm chart (chart/), and 5-language OpenAPI client publishing.
# This file owns every cluster object around it: CNPG PG 18 cluster, Barman S3
# PITR backups (cnpg_backups.tf), secrets, step-ca NATS mTLS cert, registry
# pull identity, OCI Helm release, and private Gateway HTTPRoute.
#
# Footprint envelope (Tier-1 HA): 2x delphi Go pods (128Mi req / 256Mi lim) +
# 2x CNPG PG 18 instances (2Gi req / 4Gi lim; primary rw + hot-standby ro for
# analytical SQL) = 4.25 GiB req / 8.5 GiB lim.
#
# Model access flows strictly through in-cluster LiteLLM using one scoped
# virtual key (`litellm.virtual_keys.delphi`, registered by
# `ansible/playbooks/register_litellm_virtual_keys.yml --tags delphi-models`):
#   - local embeddings:  aether/wemm-embedding-omni-9b, aether/qwen3-embedding-0.6b (TEI direct bypass)
#   - local reranker:    aether/qwen3-vl-reranker-8b
#   - local vision:      aether/qwen4-35b-a3b
#   - opt-in decision:   gemini/gemini-decision-2 (POST /v1/decisions; admin
#                        `egress_allowed = true` per collection required)

locals {
  delphi_namespace = local.namespaces["delphi"]
  delphi_host      = "delphi.home.shdr.ch"
  delphi_base_url  = "https://${local.delphi_host}"
  delphi_labels = {
    app                         = "delphi"
    "app.kubernetes.io/name"    = "delphi"
    "app.kubernetes.io/part-of" = "delphi"
  }

  # Chart version pins the Deployment/Service/PDB shape; container images track
  # `:latest` and roll via aether-k8s-roller on main pushes.
  delphi_chart_version = "0.1.0-g1200fe820a367ccc28649e61ddfdab3bdd60ad96"

  delphi_litellm_base_url = "http://litellm.litellm.svc.cluster.local:4000"
  delphi_oidc_issuer      = "https://auth.shdr.ch/realms/aether"
  delphi_k8s_oidc_issuer  = "https://oidc.k8s.home.shdr.ch"

  delphi_cnpg          = "delphi-cnpg"
  delphi_database      = "delphi"
  delphi_database_user = "delphi"
  delphi_readonly_user = "delphi_readonly"
}

# --- Secrets -----------------------------------------------------------------

resource "random_password" "delphi_database_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "delphi_cnpg_app" {
  metadata {
    name      = "delphi-cnpg-app"
    namespace = local.delphi_namespace
    labels    = local.delphi_labels
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.delphi_database_user
    password = random_password.delphi_database_password.result
  }
}

resource "random_password" "delphi_readonly_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "delphi_cnpg_readonly" {
  metadata {
    name      = "delphi-cnpg-readonly"
    namespace = local.delphi_namespace
    labels    = merge(local.delphi_labels, { "cnpg.io/reload" = "true" })
  }

  type = "kubernetes.io/basic-auth"
  data = {
    username = local.delphi_readonly_user
    password = random_password.delphi_readonly_password.result
  }
}

resource "kubernetes_secret_v1" "delphi_env" {
  metadata {
    name      = "delphi-env"
    namespace = local.delphi_namespace
    labels    = local.delphi_labels
  }

  type = "Opaque"
  data = {
    DELPHI_DATABASE_URL          = "postgres://${local.delphi_database_user}:${random_password.delphi_database_password.result}@${local.delphi_cnpg}-rw.${local.delphi_namespace}.svc.cluster.local:5432/${local.delphi_database}?sslmode=require"
    DELPHI_READONLY_DATABASE_URL = "postgres://${local.delphi_readonly_user}:${random_password.delphi_readonly_password.result}@${local.delphi_cnpg}-ro.${local.delphi_namespace}.svc.cluster.local:5432/${local.delphi_database}?sslmode=require"
    DELPHI_LITELLM_API_KEY       = local.secrets["litellm.virtual_keys.delphi"]
  }
}

# --- GitLab registry pull identity -------------------------------------------

resource "kubernetes_secret_v1" "delphi_registry" {
  metadata {
    name      = "delphi-gitlab-registry"
    namespace = local.delphi_namespace
    labels    = local.delphi_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.gitlab_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# --- step-ca issuer & 24h auto-rotated NATS mTLS client certificate ----------

resource "kubernetes_secret_v1" "delphi_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.delphi_namespace
    labels    = local.delphi_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "delphi_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.delphi_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.delphi_namespace
      labels    = local.delphi_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.delphi_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.delphi_namespace
        }
      }
    }
  })
}

resource "kubectl_manifest" "delphi_nats_cert" {
  depends_on = [kubectl_manifest.delphi_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "delphi-nats-tls"
      namespace = local.delphi_namespace
      labels    = local.delphi_labels
    }
    spec = {
      secretName  = "delphi-nats-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "delphi-server-nats"
      uris       = [local.events_nats_delphi_server_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# --- Postgres 18 (CNPG with pgvector + pg_textsearch 1.6.1) ------------------
# Physically split passage_bits (68 MB) + passage_vectors (675 MB) + BM25
# partitions fit in shared_buffers = 512MB inside 2Gi/4Gi RAM with headroom for
# pg_textsearch background segment compaction across 388k+ Mnemo emails.
# WAL archiving & daily base backups go to SeaweedFS via cnpg_backups.tf.

resource "kubectl_manifest" "delphi_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["delphi"],
    kubernetes_secret_v1.delphi_cnpg_app,
    kubernetes_secret_v1.delphi_cnpg_readonly,
    kubernetes_secret_v1.delphi_registry,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.delphi_cnpg
      namespace = local.delphi_namespace
      labels    = local.delphi_labels
      # CloudNativePG v1.30.1 does not watch ObjectStore changes. This fixed
      # restart timestamp starts a rollout after the ObjectStore updates the
      # plugin-barman-cloud memory limit (standby recreated, primary held).
      annotations = {
        "kubectl.kubernetes.io/restartedAt" = "2026-12-26T15:00:00Z"
      }
    }
    spec = {
      instances             = 2
      primaryUpdateMethod   = "switchover"
      primaryUpdateStrategy = "supervised" # Hold only during the placement rollout.
      smartShutdownTimeout  = local.cnpg_smart_shutdown_timeout
      enablePDB             = !local.cnpg_node_maintenance
      imageName             = lookup(local.aether_postgres_images, "delphi", "${local.gitlab_registry_host}/so/delphi/postgres:18.6-pgts1.6.1")
      imagePullSecrets      = [{ name = kubernetes_secret_v1.delphi_registry.metadata[0].name }]
      affinity = merge(local.off_arm_pool, {
        enablePodAntiAffinity = true
        podAntiAffinityType   = "preferred"
      })
      resources = {
        requests = { cpu = "250m", memory = "2Gi" }
        limits   = { cpu = "2000m", memory = "4Gi" }
      }
      storage = {
        size         = "50Gi"
        storageClass = local.cnpg_storage_class
      }
      postgresql = {
        shared_preload_libraries = local.pg19_configs["delphi"].shared_preload_libraries
        parameters = merge(local.pg19_configs["delphi"].parameters, {
          shared_buffers                   = "1GB"
          work_mem                         = "16MB"
          effective_cache_size             = "3GB"
          hot_standby_feedback             = "on"
          tcp_keepalives_idle              = "60"
          tcp_keepalives_interval          = "10"
          tcp_keepalives_count             = "3"
          "pg_textsearch.memory_limit"     = "64MB"
          "pg_textsearch.max_segment_size" = "256MB"
        })
      }
      plugins = local.cnpg_plugin_specs["delphi"]
      bootstrap = {
        initdb = {
          database = local.delphi_database
          owner    = local.delphi_database_user
          secret   = { name = kubernetes_secret_v1.delphi_cnpg_app.metadata[0].name }
          # pg_delphi creates a postgres-owned schema named "delphi"; keep the
          # delphi app role resolving unqualified DDL to public instead of $user.
          postInitApplicationSQL = [
            "ALTER ROLE ${local.delphi_database_user} SET search_path = public",
          ]
        }
      }
      managed = {
        roles = [{
          name            = local.delphi_readonly_user
          ensure          = "present"
          login           = true
          connectionLimit = 16
          passwordSecret  = { name = kubernetes_secret_v1.delphi_cnpg_readonly.metadata[0].name }
        }]
      }
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# Extensions managed by CNPG after postmaster starts with shared_preload_libraries.
resource "kubectl_manifest" "delphi_cnpg_database" {
  depends_on = [kubectl_manifest.delphi_cnpg_cluster]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "delphi-db"
      namespace = local.delphi_namespace
      labels    = local.delphi_labels
    }
    spec = {
      name                  = local.delphi_database
      owner                 = local.delphi_database_user
      cluster               = { name = local.delphi_cnpg }
      databaseReclaimPolicy = "retain"
      extensions = concat([
        { name = "pg_textsearch", ensure = "present" },
        { name = "vector", ensure = "present" },
      ], module.pg19["delphi"].extensions)
    }
  })

  lifecycle {
    prevent_destroy = true
  }
}

# --- Helm release ------------------------------------------------------------

resource "helm_release" "delphi" {
  depends_on = [
    kubernetes_secret_v1.delphi_env,
    kubernetes_secret_v1.delphi_registry,
    kubectl_manifest.delphi_nats_cert,
    kubectl_manifest.delphi_cnpg_cluster,
    kubectl_manifest.delphi_cnpg_database,
  ]

  name       = "delphi"
  repository = "oci://${local.gitlab_registry_host}/so/delphi/charts"
  chart      = "delphi"
  version    = local.delphi_chart_version
  namespace  = local.delphi_namespace
  wait       = true
  atomic     = true
  timeout    = 600

  lifecycle {
    precondition {
      condition     = can(regex("^0\\.1\\.0-g[0-9a-f]{40}$", local.delphi_chart_version))
      error_message = "delphi_chart_version must be the published chart version 0.1.0-g<40-char commit sha> from so/delphi CI."
    }
  }
  max_history = 5

  values = [yamlencode({
    replicaCount = local.delphi_pg19_paused ? 0 : 2
    image = {
      repository = "${local.gitlab_registry_host}/so/delphi/delphi"
      tag        = "latest"
      pullPolicy = "Always"
    }
    imagePullSecrets = [{
      name = kubernetes_secret_v1.delphi_registry.metadata[0].name
    }]
    deploymentAnnotations = {
      "reloader.stakater.com/auto" = "true"
      "roller.aether.sh/enabled"   = "true"
    }
    podLabels = {
      "aether.sh/arm-ok" = "true"
    }
    podDisruptionBudget = {
      enabled      = true
      minAvailable = 1
    }
    podAntiAffinity = {
      enabled = true
      type    = "preferred"
    }
    strategy = {
      type = "RollingUpdate"
      rollingUpdate = {
        maxUnavailable = 0
        maxSurge       = 1
      }
    }
    metrics = {
      enabled = true
      port    = 9090
    }
    resources = {
      requests = { cpu = "100m", memory = "128Mi" }
      limits   = { cpu = "1000m", memory = "256Mi" }
    }
    envFromSecrets = [
      kubernetes_secret_v1.delphi_env.metadata[0].name,
    ]
    oidcIssuerPatterns = "https://daimyo.home.shdr.ch/orgs/{org}|delphi"
    natsTLS = {
      secretName = "delphi-nats-tls"
      mountPath  = "/var/run/delphi-nats"
    }
    env = {
      DELPHI_LISTEN_ADDR             = ":8080"
      DELPHI_DB_MAX_CONNS            = "8"
      DELPHI_LITELLM_BASE_URL        = local.delphi_litellm_base_url
      DELPHI_EMBED_MODEL             = "aether/wemm-embedding-omni-9b"
      DELPHI_EMBED_MODEL_ID          = "wemm-omni-9b-q8-1024d-v1"
      DELPHI_EMBED_DIRECT_BASE_URL   = "http://llama-swap.ai-serving.svc.cluster.local:8080"
      DELPHI_EMBED_DIRECT_MODELS     = "aether/qwen3-embedding-0.6b=qwen3-embedding-0.6b"
      DELPHI_EMBED_ENCODING_FORMAT   = "base64"
      DELPHI_WORKER_CONCURRENCY      = "4"
      DELPHI_WORKER_EMBED_BATCH_JOBS = "32"
      DELPHI_RERANK_MODEL            = "aether/qwen3-vl-reranker-8b"
      DELPHI_VISION_MODEL            = "aether/qwen4-35b-a3b"
      DELPHI_DECISION_MODEL          = "gemini/gemini-decision-2"
      DELPHI_OIDC_ISSUERS            = "${local.delphi_oidc_issuer}|delphi,${local.delphi_k8s_oidc_issuer}|delphi"
      DELPHI_ADMIN_PRINCIPALS        = "${local.delphi_oidc_issuer}|${local.operator_oidc_subject},${local.delphi_oidc_issuer}|${local.id_cfg.delphi_admin_sa_sub}"
      DELPHI_CORS_ORIGINS            = "https://delphi.home.shdr.ch,https://orion.home.shdr.ch,https://mnemo.home.shdr.ch"
      DELPHI_NATS_URL                = local.events_nats_url
      DELPHI_NATS_TLS_CERT           = "/var/run/delphi-nats/tls.crt"
      DELPHI_NATS_TLS_KEY            = "/var/run/delphi-nats/tls.key"
      DELPHI_NATS_TLS_CA             = "/var/run/delphi-nats/ca.crt"
      # pg_delphi sources: collection control + fenced reconcile on DELPHI_CONTROL.
      DELPHI_NATS_CONTROL_ENABLED = "true"
      DELPHI_WORKER_ENABLED       = "true"
      # Scanned images uploaded to Pop apps (pop_messaging.tf).
      DELPHI_MEDIA_ALLOWED_PREFIXES = "${local.pop_delphi_media_base}/"
      GOMEMLIMIT                    = "190MiB"
      # Traces. otel_obi.tf excludes Delphi, whose OBI spans included the idle time of kept-alive connections.
      OTEL_EXPORTER_OTLP_ENDPOINT = "http://otel-daemonset-opentelemetry-collector.${local.namespaces["observability"]}.svc.cluster.local:4318"
      OTEL_RESOURCE_ATTRIBUTES    = "deployment.environment.name=home"
    }
  })]
}

# Declarative delegated namespace prefix grant for Daimyo (`daimyo.*`):
# allows daimyo-server's projected K8s ServiceAccount JWT to lazily create and
# manage per-org `daimyo.<org>.memory` & `daimyo.<org>.recall` collections
# without holding global Delphi admin privileges.
resource "terraform_data" "delphi_daimyo_namespace_grant" {
  depends_on = [
    helm_release.delphi,
    kubernetes_manifest.delphi_route,
  ]

  triggers_replace = [
    local.delphi_base_url,
    local.delphi_k8s_oidc_issuer,
    "daimyo.|system:serviceaccount:daimyo-system:daimyo-server|admin|egress=true|v1",
  ]

  provisioner "local-exec" {
    # Pure POSIX sh + curl (zero python3/jq dependency on management-stack).
    command = <<-EOT
      set -eu
      cfg="$(mktemp "$${TMPDIR:-/tmp}/delphi-grant.XXXXXX")"
      trap 'rm -f "$cfg"' EXIT INT TERM
      chmod 600 "$cfg"

      tok_resp="$(curl -fsS -X POST "$TOKEN_URL" \
        -d "grant_type=client_credentials" \
        -d "client_id=delphi" \
        --data-urlencode "client_secret=$CLIENT_SECRET")"
      access_token="$(printf '%s' "$tok_resp" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
      if [ -z "$access_token" ]; then
        echo "failed to mint Keycloak client_credentials token for delphi" >&2
        exit 1
      fi
      printf 'header = "Authorization: Bearer %s"\n' "$access_token" > "$cfg"

      payload='{"prefix":"daimyo.","issuer":"https://oidc.k8s.home.shdr.ch","principal_type":"subject","principal_value":"system:serviceaccount:daimyo-system:daimyo-server","permission":"admin","max_egress_allowed":true}'
      attempt=1
      while [ "$attempt" -le 5 ]; do
        if curl -fsS -X PUT -K "$cfg" -H 'Content-Type: application/json' \
          -d "$payload" "$DELPHI_URL/v1/namespace-grants" >/dev/null; then
          exit 0
        fi
        sleep 3
        attempt=$((attempt + 1))
      done
      echo "failed to upsert Delphi namespace grant for daimyo." >&2
      exit 1
    EOT
    environment = {
      TOKEN_URL     = "${local.delphi_oidc_issuer}/protocol/openid-connect/token"
      CLIENT_SECRET = local.delphi_oauth_client_secret
      DELPHI_URL    = local.delphi_base_url
    }
  }
}

# Declarative read-only namespace grants for Cicada operational agents on
# `augur.*` collections. Daimyo workload JWTs carry an ephemeral run ULID in
# `sub` and the stable workload name in `agent`, which Delphi surfaces as role
# `agent:<name>`. Scoped strictly to `augur.` (not `daimyo.personal.*`).
resource "terraform_data" "delphi_cicada_read_grants" {
  depends_on = [
    helm_release.delphi,
    kubernetes_manifest.delphi_route,
  ]

  triggers_replace = [
    local.delphi_base_url,
    "augur.|https://daimyo.home.shdr.ch/orgs/personal|role:agent:investigator,agent:investigator-agy,agent:verifier,agent:releaser|read|v1",
  ]

  provisioner "local-exec" {
    # Pure POSIX sh + curl (zero python3/jq dependency on management-stack).
    command = <<-EOT
      set -eu
      cfg="$(mktemp "$${TMPDIR:-/tmp}/delphi-cicada-grants.XXXXXX")"
      trap 'rm -f "$cfg"' EXIT INT TERM
      chmod 600 "$cfg"

      tok_resp="$(curl -fsS -X POST "$TOKEN_URL" \
        -d "grant_type=client_credentials" \
        -d "client_id=delphi" \
        --data-urlencode "client_secret=$CLIENT_SECRET")"
      access_token="$(printf '%s' "$tok_resp" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
      if [ -z "$access_token" ]; then
        echo "failed to mint Keycloak client_credentials token for delphi" >&2
        exit 1
      fi
      printf 'header = "Authorization: Bearer %s"\n' "$access_token" > "$cfg"

      for agent in investigator investigator-agy verifier releaser; do
        payload="{\"prefix\":\"augur.\",\"issuer\":\"https://daimyo.home.shdr.ch/orgs/personal\",\"principal_type\":\"role\",\"principal_value\":\"agent:$agent\",\"permission\":\"read\",\"max_egress_allowed\":false}"
        attempt=1
        ok=0
        while [ "$attempt" -le 5 ]; do
          if curl -fsS -X PUT -K "$cfg" -H 'Content-Type: application/json' \
            -d "$payload" "$DELPHI_URL/v1/namespace-grants" >/dev/null; then
            ok=1
            break
          fi
          sleep 3
          attempt=$((attempt + 1))
        done
        if [ "$ok" -ne 1 ]; then
          echo "failed to upsert Delphi namespace grant for augur. agent:$agent" >&2
          exit 1
        fi
      done
    EOT
    environment = {
      TOKEN_URL     = "${local.delphi_oidc_issuer}/protocol/openid-connect/token"
      CLIENT_SECRET = local.delphi_oauth_client_secret
      DELPHI_URL    = local.delphi_base_url
    }
  }
}

# Declarative delegated namespace prefix grant for Osprey (`osprey.*`):
# allows Osprey's projected K8s ServiceAccount JWT to manage `osprey.docs` &
# `osprey.sources` without touching any other Delphi collection.
resource "terraform_data" "delphi_osprey_namespace_grant" {
  depends_on = [
    helm_release.delphi,
    kubernetes_manifest.delphi_route,
  ]

  triggers_replace = [
    local.delphi_base_url,
    local.delphi_k8s_oidc_issuer,
    "osprey.|system:serviceaccount:osprey:osprey|admin|egress=true|v1",
  ]

  provisioner "local-exec" {
    command = <<-EOT
      set -eu
      cfg="$(mktemp "$${TMPDIR:-/tmp}/delphi-osprey-grant.XXXXXX")"
      trap 'rm -f "$cfg"' EXIT INT TERM
      chmod 600 "$cfg"

      tok_resp="$(curl -fsS -X POST "$TOKEN_URL" \
        -d "grant_type=client_credentials" \
        -d "client_id=delphi" \
        --data-urlencode "client_secret=$CLIENT_SECRET")"
      access_token="$(printf '%s' "$tok_resp" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
      if [ -z "$access_token" ]; then
        echo "failed to mint Keycloak client_credentials token for delphi" >&2
        exit 1
      fi
      printf 'header = "Authorization: Bearer %s"\n' "$access_token" > "$cfg"

      payload='{"prefix":"osprey.","issuer":"https://oidc.k8s.home.shdr.ch","principal_type":"subject","principal_value":"system:serviceaccount:osprey:osprey","permission":"admin","max_egress_allowed":true}'
      attempt=1
      while [ "$attempt" -le 5 ]; do
        if curl -fsS -X PUT -K "$cfg" -H 'Content-Type: application/json' \
          -d "$payload" "$DELPHI_URL/v1/namespace-grants" >/dev/null; then
          exit 0
        fi
        sleep 3
        attempt=$((attempt + 1))
      done
      echo "failed to upsert Delphi namespace grant for osprey." >&2
      exit 1
    EOT
    environment = {
      TOKEN_URL     = "${local.delphi_oidc_issuer}/protocol/openid-connect/token"
      CLIENT_SECRET = local.delphi_oauth_client_secret
      DELPHI_URL    = local.delphi_base_url
    }
  }
}

# pop-api may search the collections of Pop apps (`pop.*`) and nothing else. It
# writes them through NATS, where its user is confined to the same prefix.
resource "terraform_data" "delphi_pop_namespace_grant" {
  depends_on = [
    helm_release.delphi,
    kubernetes_manifest.delphi_route,
  ]

  triggers_replace = [
    local.delphi_base_url,
    local.delphi_k8s_oidc_issuer,
    "pop.|system:serviceaccount:pop:pop-api|read|egress=false|v1",
  ]

  provisioner "local-exec" {
    command = <<-EOT
      set -eu
      cfg="$(mktemp "$${TMPDIR:-/tmp}/delphi-pop-grant.XXXXXX")"
      trap 'rm -f "$cfg"' EXIT INT TERM
      chmod 600 "$cfg"

      tok_resp="$(curl -fsS -X POST "$TOKEN_URL" \
        -d "grant_type=client_credentials" \
        -d "client_id=delphi" \
        --data-urlencode "client_secret=$CLIENT_SECRET")"
      access_token="$(printf '%s' "$tok_resp" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
      if [ -z "$access_token" ]; then
        echo "failed to mint Keycloak client_credentials token for delphi" >&2
        exit 1
      fi
      printf 'header = "Authorization: Bearer %s"\n' "$access_token" > "$cfg"

      payload='{"prefix":"pop.","issuer":"https://oidc.k8s.home.shdr.ch","principal_type":"subject","principal_value":"system:serviceaccount:pop:pop-api","permission":"read","max_egress_allowed":false}'
      attempt=1
      while [ "$attempt" -le 5 ]; do
        if curl -fsS -X PUT -K "$cfg" -H 'Content-Type: application/json' \
          -d "$payload" "$DELPHI_URL/v1/namespace-grants" >/dev/null; then
          exit 0
        fi
        sleep 3
        attempt=$((attempt + 1))
      done
      echo "failed to upsert Delphi namespace grant for pop." >&2
      exit 1
    EOT
    environment = {
      TOKEN_URL     = "${local.delphi_oidc_issuer}/protocol/openid-connect/token"
      CLIENT_SECRET = local.delphi_oauth_client_secret
      DELPHI_URL    = local.delphi_base_url
    }
  }
}

# --- Private route -----------------------------------------------------------

resource "kubernetes_manifest" "delphi_route" {
  depends_on = [helm_release.delphi]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "delphi"
      namespace = local.delphi_namespace
      labels    = local.delphi_labels
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.delphi_host]
      rules = [{
        matches = [{
          path = {
            type  = "PathPrefix"
            value = "/"
          }
        }]
        backendRefs = [{
          kind = "Service"
          name = "delphi"
          port = 8080
        }]
      }]
    }
  }
}
