# Augur owns the chart, analytics schema and live event publisher. Aether
# owns credentials, event permissions, storage, placement and routing.
locals {
  augur_release = "a34bace3003ea2b6aa1824560450fcbc39e06135"
  # The image that release built. Move both together.
  augur_image     = "sha256:f3f071a6fb4bcd8e8e424dbc3ea8c542b72dc95f13849d4eb55277f296bf4c16"
  augur_namespace = lookup(local.namespaces, "augur", "augur")
  augur_cnpg      = "augur-cnpg"
  augur_db_name   = "augur"
  augur_db_user   = "augur"
  augur_db_host   = "${local.augur_cnpg}-rw.${local.augur_namespace}.svc.cluster.local"
  augur_labels = {
    "app.kubernetes.io/part-of"    = "augur"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
  augur_clickhouse_url = "https://clickhouse.home.shdr.ch"
  # These five raw tables require both SELECT and a matching row policy.
  augur_policy_sources = [
    "otel.otel_metrics_gauge", "otel.otel_metrics_sum", "otel.otel_metrics_histogram",
    "otel.otel_logs", "otel.otel_traces",
  ]
  augur_sources = concat(local.augur_policy_sources, [
    "otel.k8s_entity_events",
    "otel.profile_cpu_by_workload", "otel.profile_fleet_stacks",
    "aether.k8s_flows", "network.address_declared", "system.databases",
  ])
  # Disable automatic aggregation, sort and hash join spills on shared storage.
  # Keep the fold's lower memory/thread overrides legal. Zero means unlimited
  # for memory and temporary storage, so use a positive temporary-file fuse.
  augur_clickhouse_limits = {
    settings = <<-SQL
      ALTER USER augur SETTINGS
        max_threads = 2 MIN 1 MAX 2,
        max_memory_usage = 2500000000 MIN 1 MAX 2500000000,
        max_memory_usage_for_user = 3500000000 READONLY,
        max_bytes_before_external_group_by = 0 READONLY,
        max_bytes_ratio_before_external_group_by = 0 READONLY,
        max_bytes_before_external_sort = 0 READONLY,
        max_bytes_ratio_before_external_sort = 0 READONLY,
        max_bytes_before_external_join = 0 READONLY,
        max_bytes_ratio_before_external_join = 0 READONLY,
        join_algorithm = 'direct,parallel_hash,hash' READONLY,
        max_temporary_data_on_disk_size_for_user = 1 READONLY,
        max_local_read_bandwidth = 100000000 READONLY,
        max_local_write_bandwidth = 20000000 READONLY,
        cancel_http_readonly_queries_on_client_close = 1 MIN 1 MAX 1
    SQL
    quota    = <<-SQL
      CREATE QUOTA OR REPLACE augur_hourly KEYED BY user_name
        FOR INTERVAL 1 hour MAX read_bytes = 300000000000, written_bytes = 15000000000
        TO augur
    SQL
  }
}

resource "random_password" "augur_clickhouse" {
  length  = 40
  special = false
}

# The privileged connection exists only during provisioning. Augur can
# create its own tables and views, and only reads upstream telemetry.
resource "terraform_data" "augur_clickhouse" {
  triggers_replace = [
    local.augur_clickhouse_url,
    local.augur_sources,
    sha256(random_password.augur_clickhouse.result),
  ]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      ch() {
        curl --fail --silent --show-error --user "aether:$ADMIN_CH_PASS" \
          --data-binary "$1" "${local.augur_clickhouse_url}/" >/dev/null
      }
      ch "CREATE DATABASE IF NOT EXISTS augur"
      ch "CREATE USER IF NOT EXISTS augur IDENTIFIED WITH sha256_hash BY '$PW_HASH'"
      ch "ALTER USER augur IDENTIFIED WITH sha256_hash BY '$PW_HASH'"
      ch "GRANT SELECT, INSERT, CREATE TABLE, CREATE VIEW ON augur.* TO augur"
      for table in ${join(" ", local.augur_sources)}; do
        ch "GRANT SELECT ON $table TO augur"
      done
    EOT
    environment = {
      ADMIN_CH_PASS = local.secrets["clickhouse.password"]
      PW_HASH       = sha256(random_password.augur_clickhouse.result)
    }
  }
}

resource "terraform_data" "augur_clickhouse_limits" {
  triggers_replace = [terraform_data.augur_clickhouse.id, local.augur_clickhouse_limits]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      for sql in "$SETTINGS" "$QUOTA"; do
        response=$(curl --fail --silent --show-error --user "aether:$ADMIN_CH_PASS" \
          --data-binary "$sql" "${local.augur_clickhouse_url}/?wait_end_of_query=1")
        if [[ -n "$response" ]]; then
          echo "Unexpected ClickHouse response while installing Augur limits" >&2
          exit 1
        fi
      done
    EOT
    environment = {
      ADMIN_CH_PASS = local.secrets["clickhouse.password"]
      SETTINGS      = local.augur_clickhouse_limits.settings
      QUOTA         = local.augur_clickhouse_limits.quota
    }
  }
}

# Aether denies raw telemetry rows to principals without a matching policy.
# Restrict this to the existing inputs. The staff roles also grant other databases
# and their read-only profiles would block analytical writes to augur.*.
resource "terraform_data" "augur_otel_rows" {
  triggers_replace = [terraform_data.augur_clickhouse.id, local.augur_policy_sources]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      for table in ${join(" ", local.augur_policy_sources)}; do
        curl --fail --silent --show-error --user "aether:$ADMIN_CH_PASS" \
          --data-binary "CREATE ROW POLICY OR REPLACE augur_rows ON $table FOR SELECT USING 1 TO augur" \
          "${local.augur_clickhouse_url}/" >/dev/null
      done
    EOT
    environment = {
      ADMIN_CH_PASS = local.secrets["clickhouse.password"]
    }
  }
}

resource "kubernetes_secret_v1" "augur_clickhouse" {
  metadata {
    name      = "augur-clickhouse"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }
  data = {
    user     = "augur"
    password = random_password.augur_clickhouse.result
  }
}

locals {
  augur_s3_endpoint = "https://s3.seaweed.home.shdr.ch"
  augur_s3_bucket   = "augur"
  augur_s3_region   = "us-east-1"
}

# Scoped SeaweedFS S3 credentials for Augur's `ticks/` and `models/` prefixes.
# The identity is rendered into db_backups.tf's seaweedfs-s3.json and pushed with
# `task seaweedfs:s3-identities:deploy`.
resource "random_password" "augur_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "augur_s3_secret_key" {
  length  = 40
  special = false
}

# Same bucket creation as orion.tf (terraform_data.orion_buckets): curl --aws-sigv4
# with the SeaweedFS admin identity, creating the bucket only if HEAD fails.
resource "terraform_data" "augur_buckets" {
  triggers_replace = [local.augur_s3_bucket]

  provisioner "local-exec" {
    command = <<-EOT
      set -eu
      url="$S3_ENDPOINT/$S3_BUCKET"
      if ! curl -fsSI --aws-sigv4 "aws:amz:us-east-1:s3" \
        --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
        "$url" >/dev/null 2>&1; then
        curl -fsS -X PUT --aws-sigv4 "aws:amz:us-east-1:s3" \
          --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
          -H "x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" \
          "$url" >/dev/null
      fi
    EOT
    environment = {
      AWS_ACCESS_KEY_ID     = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY = local.secrets["seaweedfs.s3_admin_secret_key"]
      S3_ENDPOINT           = local.augur_s3_endpoint
      S3_BUCKET             = local.augur_s3_bucket
    }
  }
}

# Key names follow orion-env (orion.tf orion_env): S3_ENDPOINT, S3_BUCKET,
# S3_REGION, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY. Nothing consumes this
# secret yet; the Augur chart does not support S3.
resource "kubernetes_secret_v1" "augur_s3" {
  metadata {
    name      = "augur-s3"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }

  type = "Opaque"
  data = {
    S3_ENDPOINT          = local.augur_s3_endpoint
    S3_BUCKET            = local.augur_s3_bucket
    S3_REGION            = local.augur_s3_region
    S3_ACCESS_KEY_ID     = random_password.augur_s3_access_key.result
    S3_SECRET_ACCESS_KEY = random_password.augur_s3_secret_key.result
  }
}

resource "kubernetes_secret_v1" "augur_registry" {
  metadata {
    name      = "augur-registry"
    namespace = local.augur_namespace
    labels    = local.augur_labels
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

resource "kubernetes_secret_v1" "augur_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }
  data = { password = local.secrets["step_ca.provisioner_password"] }
}

resource "kubectl_manifest" "augur_step_issuer" {
  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata   = { name = "step-ca", namespace = local.augur_namespace, labels = local.augur_labels }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.augur_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.augur_namespace
        }
      }
    }
  })
}

moved {
  from = kubectl_manifest.augur_nats_cert
  to   = kubectl_manifest.augur_nats_cert["augur"]
}

resource "kubectl_manifest" "augur_nats_cert" {
  for_each = {
    augur         = try(local.platform_cfg.events_nats_augur_uri, "spiffe://aether.shdr.ch/nats/events/augur")
    augur-trainer = try(local.platform_cfg.events_nats_augur_trainer_uri, "spiffe://aether.shdr.ch/nats/events/augur-trainer")
  }
  depends_on = [kubectl_manifest.augur_step_issuer]
  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata   = { name = "${each.key}-nats-client", namespace = local.augur_namespace, labels = local.augur_labels }
    spec = {
      secretName  = "${each.key}-nats-client"
      duration    = "24h"
      renewBefore = "8h"
      privateKey  = { algorithm = "ECDSA", size = 256 }
      usages      = ["client auth"]
      commonName  = "${each.key}-nats"
      uris        = [each.value]
      issuerRef   = { name = "step-ca", kind = "StepIssuer", group = "certmanager.step.sm" }
    }
  })
}

# The API receives browser traffic through the home gateway and keyless
# RFC 8693 OIDC-exchanged MCP traffic solely from Meridian. The otel-cluster
# collector also reaches the same port to scrape /metrics.
resource "kubectl_manifest" "augur_api_ingress" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "augur-api", namespace = local.augur_namespace, labels = local.augur_labels }
    spec = {
      endpointSelector = { matchLabels = { "app.kubernetes.io/name" = "augur" } }
      ingress = [
        {
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.meridian_namespace
              "app.kubernetes.io/name"          = "meridian"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.namespaces["observability"]
              "app.kubernetes.io/instance"      = "otel-cluster"
              "app.kubernetes.io/name"          = "opentelemetry-collector"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
      ]
    }
  })
}

resource "kubernetes_persistent_volume_claim_v1" "augur_models" {
  metadata {
    name      = "augur-models"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }
  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = local.platform_cfg.storage_class_cephfs
    resources {
      requests = { storage = "32Gi" }
    }
  }
  wait_until_bound = false
}

resource "random_password" "augur_postgres" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "augur_postgres_auth" {
  metadata {
    name      = "augur-cnpg-auth"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }
  type = "kubernetes.io/basic-auth"
  data = {
    username = local.augur_db_user
    password = random_password.augur_postgres.result
  }
}

resource "kubernetes_secret_v1" "augur_postgres_url" {
  metadata {
    name      = "augur-postgres-url"
    namespace = local.augur_namespace
    labels    = local.augur_labels
  }
  type = "Opaque"
  data = {
    uri = "postgresql://${local.augur_db_user}:${random_password.augur_postgres.result}@${local.augur_db_host}:5432/${local.augur_db_name}?sslmode=verify-full"
  }
}

# Dedicated Aether Postgres PG19 cluster for Augur's operational state store
# (replaces single-writer SQLite WAL contention with MVCC and prepares for
# pg_delphi + pg_jetstream).
resource "kubectl_manifest" "augur_cnpg" {
  depends_on = [
    kubernetes_secret_v1.augur_registry,
    kubernetes_secret_v1.augur_postgres_auth,
  ]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.augur_cnpg
      namespace = local.augur_namespace
      labels    = local.augur_labels
    }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      imageName            = local.aether_postgres_images["augur"]
      imagePullSecrets     = [{ name = kubernetes_secret_v1.augur_registry.metadata[0].name }]
      storage              = { size = "20Gi", storageClass = local.cnpg_storage_class }
      resources = {
        requests = { cpu = "250m", memory = "512Mi" }
        limits   = { cpu = "2", memory = "4Gi" }
      }
      postgresql = merge(try(local.pg19_cluster_overrides["augur"].postgresql, {}), {
        parameters = merge(local.pg19_configs["augur"].parameters, {
          max_connections = "200"
          shared_buffers  = "512MB"
          wal_level       = "logical"
        })
      })
      bootstrap = {
        initdb = {
          database = local.augur_db_name
          owner    = local.augur_db_user
          secret   = { name = kubernetes_secret_v1.augur_postgres_auth.metadata[0].name }
        }
      }
    }
  })
  lifecycle {
    prevent_destroy = true
  }
}

resource "helm_release" "augur" {
  depends_on = [
    terraform_data.augur_otel_rows,
    terraform_data.augur_clickhouse_limits,
    kubectl_manifest.augur_nats_cert,
    kubectl_manifest.augur_api_ingress,
    kubectl_manifest.augur_cnpg,
    kubernetes_secret_v1.augur_postgres_url,
  ]

  name             = "augur"
  namespace        = local.augur_namespace
  repository       = "oci://${local.gitlab_registry_host}/so/augur/charts"
  chart            = "augur"
  version          = "0.1.0-g${local.augur_release}"
  create_namespace = false
  atomic           = true
  wait             = true
  timeout          = 1200
  max_history      = 5

  values = [yamlencode({
    hostname         = "augur.home.shdr.ch"
    imagePullSecrets = [{ name = kubernetes_secret_v1.augur_registry.metadata[0].name }]
    gateway          = { enabled = true, name = "main-gateway", namespace = "default" }
    pop              = { namespace = local.pop_namespace, createReferenceGrant = true }
    augur = {
      # Verify the limits through the scorer account before starting the detector.
      enabled = true
      image = {
        repository = "${local.gitlab_registry_host}/so/augur/augur"
        digest     = local.augur_image
        pullPolicy = "IfNotPresent"
      }
      auth = { mode = "proxy", proxyHeader = "X-Forwarded-User" }
      mcp = {
        audience                 = "augur"
        oidcIssuer               = "https://auth.shdr.ch/realms/aether"
        operatorSubject          = local.operator_oidc_subject
        oidcClients              = ["meridian-exchange", "augur"]
        discoveryClients         = ["meridian-exchange"]
        discoveryServiceAccounts = ["service-account-meridian-exchange"]
        daimyoIssuer             = "https://daimyo.home.shdr.ch/orgs/personal"
      }
      clickhouse = {
        url = local.augur_clickhouse_url
        authSecretRef = {
          name    = kubernetes_secret_v1.augur_clickhouse.metadata[0].name
          userKey = "user"
        }
      }
      postgres = {
        enabled = true
        urlSecretRef = {
          name = kubernetes_secret_v1.augur_postgres_url.metadata[0].name
          key  = "uri"
        }
        caCertSecretRef = {
          name = "${local.augur_cnpg}-ca"
          key  = "ca.crt"
        }
        pgJetstream = false
      }
      # Full OTel windows can exceed 2,000 frames. Keep the scoring deadline
      # below the ten-second tick and allow concurrent replay and checkpoint I/O.
      mlDeadlineMs = 6500
      resources = {
        requests = { cpu = "1", memory = "2Gi" }
        limits   = { cpu = "4", memory = "8Gi" }
      }
      # 10,000 replay ticks at 2.67 MB each plus checkpoint, indexes and outbox.
      persistence = { storageClassName = local.platform_cfg.storage_class_ceph_rbd, size = "48Gi" }
    }
    nats = {
      enabled       = true
      url           = local.events_nats_url
      tlsSecretName = "augur-nats-client"
      stream        = "AUGUR"
      subject       = "augur.episodes.v1"
    }
    # Off since 2026-12-23: Augur detects drift and relationships natively, and
    # these two held about 15 GB on talos-neo, a control plane node.
    ml = {
      enabled       = false
      coldStart     = true
      artifactClaim = kubernetes_persistent_volume_claim_v1.augur_models.metadata[0].name
      image = {
        repository = "${local.gitlab_registry_host}/so/augur/augur-ml"
        tag        = "main"
        digest     = ""
        pullPolicy = "Always"
      }
      # Every 30 steps (~5m) instead of every 10s step cuts 66 MB Ceph RBD
      # checkpoint writes 30x (~24 -> 0.8 GB/hr raw) while keeping step latency
      # at ~58ms. Co-locate 140 MiB VRAM workload on talos-neo so talos-smith's
      # GTX 1660 Super drops from P2/36W to P8/10W idle (~31W AC saved 24/7).
      checkpoint = {
        storageClassName = local.platform_cfg.storage_class_ceph_rbd
        intervalSteps    = 30
      }
      gpu       = { enabled = true, preferredHost = "talos-neo" }
      resources = { requests = { cpu = "1", memory = "2Gi" } }
    }
    trainer = {
      enabled = false
      host    = "talos-neo"
      gpu     = { enabled = true, count = 1 }
      queue = {
        enabled       = false
        tlsSecretName = "augur-trainer-nats-client"
      }
    }
    training = { enabled = false }
  })]
}

# Augur runs the digest pinned above, so aether-k8s-roller leaves it alone.
resource "kubernetes_annotations" "augur_roller" {
  for_each = toset(["augur"])

  depends_on = [helm_release.augur]

  api_version = "apps/v1"
  kind        = "Deployment"

  metadata {
    name      = each.value
    namespace = local.augur_namespace
  }

  annotations = {
    "roller.aether.sh/enabled" = "false"
  }

  field_manager = "roller-optin"
  force         = true
}
