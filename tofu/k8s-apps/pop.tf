locals {
  pop_namespace        = local.namespaces["pop"]
  pop_database         = "pop"
  pop_database_user    = "pop"
  pop_database_cluster = "pop"
  pop_database_host    = "${local.pop_database_cluster}-rw.${local.pop_namespace}.svc.cluster.local"
  pop_cnpg_image       = "${local.gitlab_registry_host}/so/gnomon/cnpg:18.7-gnomon1.0.2@sha256:55319d1afd8f563ab61329102d125e21c81d34fd52c25321d3b2bd9fe45429f5"
  pop_otel_endpoint    = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
  # wash (pop host group) exports only via gRPC OTLP (wasmcloud.tf).
  pop_otel_grpc_endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4317"
  # Grafana Explore on the ClickHouse datasource (uid clickhouse): trace-view
  # SQL (plugin 4.21 format 3 / queryType traces, documented column aliases)
  # over otel.otel_traces. pop.project/pop.deploy_id are RESOURCE attributes
  # (pop functions set them via OTEL_RESOURCE_ATTRIBUTES), verified live.
  # PROJECT/DEPLOY survive urlencode and become the {project}/{deploy}
  # placeholders pop-api fills in; empty deploy -> LIKE '%' matches all.
  pop_grafana_explore = replace(replace(
    "https://grafana.home.shdr.ch/explore?schemaVersion=1&panes=${urlencode(jsonencode({ t = {
      datasource = "clickhouse"
      queries = [{
        refId      = "A"
        datasource = { type = "grafana-clickhouse-datasource", uid = "clickhouse" }
        editorType = "sql"
        format     = 3
        queryType  = "traces"
        rawSql     = "SELECT TraceId AS traceID, SpanId AS spanID, SpanName AS operationName, ParentSpanId AS parentSpanID, ServiceName AS serviceName, Duration / 1000000 AS duration, Timestamp AS startTime, arrayMap(key -> map('key', key, 'value', SpanAttributes[key]), mapKeys(SpanAttributes)) AS tags, arrayMap(key -> map('key', key, 'value', ResourceAttributes[key]), mapKeys(ResourceAttributes)) AS serviceTags, if(StatusCode IN ('Error', 'STATUS_CODE_ERROR'), 2, 0) AS statusCode FROM otel.otel_traces WHERE Timestamp >= $__fromTime AND Timestamp <= $__toTime AND ResourceAttributes['pop.project'] = 'PROJECT' AND ResourceAttributes['pop.deploy_id'] LIKE 'DEPLOY%' ORDER BY startTime ASC"
      }]
      range = { from = "now-6h", to = "now" }
    } }))}&orgId=1",
  "PROJECT", "{project}"), "DEPLOY", "{deploy}")
  # Immutable digests emitted by the pop CI images job (pipeline #20932).
  # pop-api and pop-origin: so/pop main 012443f (first-class project domains,
  # direct Host routing, Turmeric origins sync, LAN consent=auto, and
  # authenticated deploy file-read endpoints/MCP/CLI).
  # pop-api and pop-origin: so/pop main 818b8cc (OrgConfig.ci_roles, longest-prefix
  # ci_project_paths matching, pop deploy --create / --preserve-prefix, pop-cli OCI).
  # pop-api: so/pop main 891cb6c (pipeline #22160): keyed deploy begin, stable project id,
  # guarded finalize, BIGINT cursor fix (MR !11).
  # pop-origin: so/pop main 3f4cdd02 (pipeline #23422): includes a48616a7 accepting
  # OrgConfig.ci_roles in the shared pop-orgs document (plus rust-otel-kit adoption).
  # pop-api, pop-origin and chart: so/pop main 00510d8 (pipeline #25420): streaming
  # function responses (WASI 0.3), dedicated host groups, live streams over NATS,
  # visitor identity for functions, function data (held off by pop_fn_data_enabled).
  # The precondition on helm_release.pop keeps refusing to apply if either tag
  # is ever reset to null.
  # pop-api and pop-origin: so/pop main 7350d10 (pipeline #28054): bearer OIDC
  # authentication on SSO sites via POST /internal/session/bearer.
  # pop-api, pop-origin and chart: so/pop main c0b70c3 (pipeline #29068): jobs,
  # schedules, NATS KV, uploads and search (pop_messaging.tf).
  # pop-api, pop-origin and chart: so/pop main a302698 (pipeline #29281): function
  # database writes keep the page's pin; a first deploy with jobs no longer deadlocks.
  # pop-api, pop-origin and chart: so/pop main cdb3478 (pipeline #29376): schedules
  # in the form NATS accepts; production functions with data run apart from preview.
  # pop-api and chart: so/pop main b99b681 (pipeline #29451): a deploy no longer
  # delays the jobs queued right after it.
  # pop-api, pop-origin and chart: so/pop main e488aaa (pipeline #33566): id ranges,
  # size limits per app and document deletes. No schema change.
  # pop-api, pop-origin and chart: so/pop main 1e1c72f (pipeline #33596): counts and
  # sums over records, and indexes on declared fields (they wait for pg_lattice 0.2.0).
  # pop-api, pop-origin and chart: so/pop main 6bf9266 (pipeline #33730): audio, video,
  # GIF and WebP files, and owners can delete files. No schema change.
  # pop-api, pop-origin and chart: so/pop main b27300a (pipeline #36897): 1,000-row
  # list pages (4 MiB cap), separate live-query allowance, 5-min SSE streams with
  # 15 s access checks (Prefer: wait=300). No schema change.
  # pop-api, pop-origin and chart: so/pop main 130090b (pipeline #38315):
  # model/gltf-binary scanned file support and #fragment-preserving cold SSO
  # login trampoline + /_pop/login endpoint. No schema change.
  pop_api_image_tag    = "sha256:36a845846a39bafd4b0e33788f1401512ec3130da08ff8ec5b4b6a7508c232b2"
  pop_origin_image_tag = "sha256:5e98ea8aba10b974a4cbe1c9be0c4762ee083ab1ee86c0d50e8161df43cd516c"

  # Review CF-VisitorE F4: directory mount — kubelet refreshes directory
  # ConfigMap mounts on update but NEVER subPath mounts.
  pop_orgs_file     = "/etc/pop/orgs/pop-orgs.json"
  pop_webhook_cidrs = { pods = ["10.244.0.0/16"], services = ["10.96.0.0/12"], lan = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"] }
  # Org `issuer` is the literal token `iss` pop-api matches per org (spec seed
  # orgs). local.oidc_issuer_url is already the full aether realm URL
  # (https://auth.shdr.ch/realms/aether — talos_cluster.tf), so the realm URLs
  # are spelled out here; suffixing the var would double the /realms path and
  # no Keycloak token would ever match an org.
  # pop edge-live (so/pop branch `edge-live`, decisions §40 live streams and
  # §41 visitor identity for functions; integrated on `platform-integrate`). pop-api and pop-origin parse the org
  # document with deny_unknown_fields, so `project_grants` and the chart's
  # `live` values may only ship once pop_api_image_tag, pop_origin_image_tag
  # and pop_chart_release point at a build containing edge-live. Flip this
  # in the same change as that bump. Everything else here (Keycloak exchange,
  # NATS user, client cert, network policy) is inert for older builds.
  pop_edge_live = true
  # Platform grants per Pop project (pop decisions §40/§41). `pop.toml` only
  # requests: `[identity] audiences` must appear in identity_audiences (and
  # have an audience mapper on the realm's pop-visitor client, keycloak.tf),
  # and `[live.<channel>]` subjects must sit inside a `live` entry, whose
  # account is the NATS account pop-origin connects to with the matching
  # client cert below (events_nats.tf `pop-live` user enforces the same
  # filters server-side).
  pop_project_grants_aether = {
    # Orion's Pop-hosted views of Daimyo sessions (org personal): the
    # function calls Daimyo as the visitor, the browser follows the session
    # log through /_pop/live (resumable): Daimyo's per-session log subject
    # `daimyo.personal.sessionlog.<session>` in stream SESSIONLOG-personal,
    # whose payloads carry a gap-free session-wide `sequence` (Daimyo spec
    # §12.2).
    orion = {
      identity_audiences = ["daimyo"]
      live = [
        { account = "personal", stream = "SESSIONLOG-personal", subjects = ["daimyo.personal.sessionlog.>"] },
      ]
    }
  }
  pop_orgs = {
    aether = merge({ for k, v in { project_grants = local.pop_project_grants_aether } : k => v if local.pop_edge_live }, {
      slug               = "aether"
      display_name       = "Aether"
      issuer             = "https://auth.shdr.ch/realms/aether"
      audience           = "pop"
      roles_claim        = "roles"
      role_map           = { "pop:deploy" = "pop:deploy", "pop:create" = "pop:create", "pop:admin" = "pop:admin" }
      clients            = { cli = "pop-cli", mcp = "pop-mcp", visitor = "pop-visitor", agent = "pop-agent" }
      visitor_secret_ref = { file = "/var/run/pop/visitor/aether" }
      # Any personal `so/*` repo can deploy declaratively via zero-secret GitLab
      # CI `id_tokens` (`aud: pop`), including idempotent project creation
      # (`--create`), without per-site Aether edits or clickops. pop-api uses
      # longest-prefix matching, so `seven30`'s `so/attaining/*` wins.
      ci_project_paths = ["so/*"]
      ci_roles         = ["pop:deploy", "pop:create"]
      # Daimyo task tokens from org `personal` (daimyo.tf `pop` grant,
      # auth.taskToken audience pop): pop:deploy and pop:create, never admin;
      # pop's audit records the task as actor and the delegating person from
      # `act`.
      # A call through Meridian (meridian.tf `pop` source) carries a token
      # exchanged at the caller's own issuer: an agent's is this same Daimyo
      # token, and a person's is a realm token whose roles Keycloak limits to
      # pop:deploy and pop:create (keycloak.tf meridian_exchange).
      agent_issuers = [
        { issuer = "https://daimyo.home.shdr.ch/orgs/personal", audience = "pop", roles = ["pop:deploy", "pop:create"] },
      ]
    })
    seven30 = {
      slug               = "seven30"
      display_name       = "Seven30"
      issuer             = "https://auth.shdr.ch/realms/seven30"
      audience           = "pop"
      roles_claim        = "roles"
      role_map           = { "pop:deploy" = "pop:deploy", "pop:create" = "pop:create", "pop:admin" = "pop:admin" }
      clients            = { cli = "pop-cli", mcp = "pop-mcp", visitor = "pop-visitor", agent = "pop-agent" }
      visitor_secret_ref = { file = "/var/run/pop/visitor/seven30" }
      # Seven30 and Attaining repos publish via zero-secret GitLab CI OIDC
      # (`so/attaining/*` wins over `aether`'s `so/*` via longest-prefix match).
      ci_project_paths = ["seven30/*", "so/attaining/*"]
      ci_roles         = ["pop:deploy", "pop:create"]
      agent_issuers = [
        { issuer = "https://daimyo.home.shdr.ch/orgs/seven30", audience = "pop", roles = ["pop:deploy", "pop:create"] },
      ]
    }
  }
}

resource "kubernetes_secret_v1" "pop_db_api" {
  metadata {
    name      = "pop-db-api"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { DATABASE_URL = "postgresql://${local.pop_database_user}:${random_password.pop_database_password.result}@${local.pop_database_host}:5432/${local.pop_database}?sslmode=disable" }
}

resource "kubernetes_secret_v1" "pop_db_origin" {
  metadata {
    name      = "pop-db-origin"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { DATABASE_URL = "postgresql://pop_origin:${random_password.pop_origin_password.result}@${local.pop_database_host}:5432/${local.pop_database}?sslmode=disable" }
}

resource "random_password" "pop_database_password" {
  length  = 32
  special = false
}

resource "random_password" "pop_origin_password" {
  length  = 32
  special = false
}

# Pulls both the legacy Gnomon image and standard Aether Postgres.
resource "kubernetes_secret_v1" "pop_gitlab_registry" {
  metadata {
    name      = "pop-gitlab-registry"
    namespace = local.pop_namespace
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

resource "kubernetes_secret_v1" "pop_cnpg_app" {
  metadata {
    name      = "pop-cnpg-app"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { username = local.pop_database_user, password = random_password.pop_database_password.result }
}

resource "kubernetes_secret_v1" "pop_cnpg_origin" {
  metadata {
    name      = "pop-origin-db"
    namespace = local.pop_namespace
  }
  type = "Opaque"
  data = { username = "pop_origin", password = random_password.pop_origin_password.result }
}

# The init SQL goes through a ConfigMap (postInitApplicationSQLRefs), not the
# inline postInitApplicationSQL list: CNPG passes the inline list to the init
# pod as container args, where Kubernetes $(VAR) expansion rewrites `$$` to `$`
# and breaks every dollar-quoted DO block (seen on the first pop bootstrap).
resource "kubernetes_config_map_v1" "pop_cnpg_init_sql" {
  metadata {
    name      = "pop-cnpg-init-sql"
    namespace = local.pop_namespace
  }
  data = {
    "init.sql" = <<-SQL
      DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pop_origin') THEN CREATE ROLE pop_origin LOGIN; END IF; END $$;
      GRANT SELECT ON ALL TABLES IN SCHEMA public TO pop_origin;
      ALTER DEFAULT PRIVILEGES FOR ROLE ${local.pop_database_user} IN SCHEMA public GRANT SELECT ON TABLES TO pop_origin;
      DO $$ BEGIN IF to_regclass('public.aliases') IS NOT NULL AND to_regclass('public.deploys') IS NOT NULL THEN EXECUTE 'GRANT SELECT ON aliases, deploys TO pop_origin'; END IF; END $$;
    SQL
  }
}

resource "kubectl_manifest" "pop_cnpg_cluster" {
  depends_on = [kubernetes_secret_v1.pop_cnpg_app, kubernetes_secret_v1.pop_cnpg_origin, kubernetes_config_map_v1.pop_cnpg_init_sql, kubernetes_secret_v1.pop_fn_bootstrap_cnpg, kubernetes_secret_v1.pop_gitlab_registry, kubectl_manifest.pop_data_nats_cert]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata   = { name = local.pop_database_cluster, namespace = local.pop_namespace }
    spec = {
      instances            = 1
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      enablePDB            = !local.cnpg_node_maintenance
      # PG18 uses the legacy amd64 Gnomon image. Standard Aether PG19
      # ships both extensions. Preserve the C locale, preload and OTLP settings.
      imageName        = lookup(local.aether_postgres_images, "pop", local.pop_cnpg_image)
      imagePullSecrets = [{ name = kubernetes_secret_v1.pop_gitlab_registry.metadata[0].name }]
      affinity         = { nodeSelector = { "kubernetes.io/arch" = "amd64" } }
      # pg_jetstream's NATS client cert, re-read on every reconnect.
      projectedVolumeTemplate = {
        defaultMode = 288 # 0440, readable by the postgres group
        sources = [{
          secret = {
            name = "pop-data-nats-postgres-tls"
            items = [
              { key = "tls.crt", path = "nats/tls.crt" },
              { key = "tls.key", path = "nats/tls.key" },
              { key = "ca.crt", path = "nats/ca.crt" },
            ]
          }
        }]
      }
      # gnomon_c's OpenTelemetry export: spans for gnomon function calls in
      # statements that carry a sampled traceparent, and the module's
      # counters, to the node's collector (pop-egress allows it). Nothing is
      # traced until a database runs `create extension gnomon`.
      postgresql = {
        shared_preload_libraries = local.pg19_configs["pop"].shared_preload_libraries
        # pop function databases (pop_fn_data.tf): an `fn_*` role may log in
        # only to the database of the same name; every other database rejects
        # it. CNPG puts these before its catch-all `host all all all` rule.
        pg_hba = [
          "host sameuser /^fn_[a-z0-9_]+$ all scram-sha-256",
          "host all /^fn_[a-z0-9_]+$ all reject",
          # pop `[db]` visitors (pop_data.tf) never reach the shared databases.
          "host postgres,${local.pop_database},pop_template /^pv_[a-z0-9_]+$ all reject",
        ]
        parameters = merge(local.pg19_configs["pop"].parameters, {
          "gnomon.otel_endpoint"            = local.pop_otel_endpoint
          "gnomon.otel_service_name"        = "pop-postgres"
          "gnomon.otel_resource_attributes" = "k8s.namespace.name=${local.pop_namespace},db.cnpg.cluster=${local.pop_database_cluster}"
          # pop-api registers each app database that has jobs. Each takes one
          # slot and one worker. An undelivered backlog may hold at most 2 GB
          # of the 100 GiB volume.
          "pg_jetstream.databases"             = ""
          "pg_jetstream.schedule_under_target" = "on"
          "max_slot_wal_keep_size"             = "2GB"
          "max_replication_slots"              = "64"
          "max_worker_processes"               = "64"
        })
      }
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { memory = "1Gi" }
      }
      storage = { size = "100Gi", storageClass = local.cnpg_storage_class }
      bootstrap = { initdb = {
        database = local.pop_database
        owner    = local.pop_database_user
        secret   = { name = kubernetes_secret_v1.pop_cnpg_app.metadata[0].name }
        postInitApplicationSQLRefs = {
          configMapRefs = [{ name = kubernetes_config_map_v1.pop_cnpg_init_sql.metadata[0].name, key = "init.sql" }]
        }
      } }
      managed = { roles = [
        { name = "pop_origin", login = true, passwordSecret = { name = kubernetes_secret_v1.pop_cnpg_origin.metadata[0].name } },
        # Creates the unmanaged pop_fn_admin once (pop_fn_data.tf) and is then
        # unused: CNPG would revoke a managed role's memberships in the fn_*
        # roles it creates, so the role that creates them cannot be managed.
        # It also creates pop_data (pop_data.tf). Only a role with BYPASSRLS
        # can grant that attribute.
        { name = "pop_fn_bootstrap", login = true, createrole = true, createdb = true, bypassrls = true, passwordSecret = { name = kubernetes_secret_v1.pop_fn_bootstrap_cnpg.metadata[0].name } },
      ] }
      plugins = local.cnpg_plugin_specs["pop"]
    }
  })
  lifecycle { prevent_destroy = true }
}

locals {
  # Pinned so/pop main commit SHA whose CI published
  # oci://registry.gitlab.home.shdr.ch/so/pop/charts/pop:0.1.0-g<sha>.
  pop_chart_release = "130090b11f7fe2e3885919a5c3a0aa1dfb57fcd6"
}

resource "terraform_data" "pop_chart" {
  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.pop_chart_release))
      error_message = "pop_chart_release must be a 40-char commit SHA published by so/pop chart-publish CI."
    }
  }
}

# --- pop-origin live streams: aether-nats mTLS identity ---------------------
# pop-origin connects to `aether-nats` with an auto-rotated 24h step-ca client
# cert carrying events_nats_pop_live_personal_uri, which NATS
# `verify_and_map` maps to the least-privilege `pop-live` user in account
# `personal` (events_nats.tf). Same pattern as orion.tf.

resource "kubernetes_config_map_v1" "pop_nats_ca" {
  metadata {
    name      = "pop-nats-ca"
    namespace = local.pop_namespace
  }
  data = { "ca.crt" = local.step_ca_root_pem }
}

# The StepIssuer `step-ca` and its `step-ca-provisioner` secret in this
# namespace already exist: k8s-platform wasmcloud.tf creates them for the pop
# host group's NATS certs, so pop-origin's client cert reuses that issuer.

resource "kubectl_manifest" "pop_nats_personal_cert" {
  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata   = { name = "pop-nats-personal-tls", namespace = local.pop_namespace }
    spec = {
      secretName  = "pop-nats-personal-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey  = { algorithm = "ECDSA", size = 256 }
      usages      = ["client auth"]
      commonName  = "pop-live-personal"
      uris        = [local.events_nats_pop_live_personal_uri]
      issuerRef   = { name = "step-ca", kind = "StepIssuer", group = "certmanager.step.sm" }
    }
  })
}

# Platform Events NATS mTLS client cert for `pop-api` (`POP` stream:
# `pop.<org>.feedback.submitted` -> Cicada `daimyo.<org>.ext.barnacle`).
resource "kubectl_manifest" "pop_nats_events_cert" {
  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata   = { name = "pop-nats-events-tls", namespace = local.pop_namespace }
    spec = {
      secretName  = "pop-nats-events-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey  = { algorithm = "ECDSA", size = 256 }
      usages      = ["client auth"]
      commonName  = "pop-api-events"
      uris        = ["spiffe://aether.shdr.ch/nats/events/pop-api"]
      issuerRef   = { name = "step-ca", kind = "StepIssuer", group = "certmanager.step.sm" }
    }
  })
}

resource "kubernetes_config_map_v1" "pop_orgs" {
  metadata {
    name      = "pop-orgs"
    namespace = local.pop_namespace
  }
  data = { "pop-orgs.json" = jsonencode({ orgs = values(local.pop_orgs) }) }
}

resource "helm_release" "pop" {
  depends_on = [terraform_data.pop_chart, kubectl_manifest.pop_cnpg_cluster, kubernetes_config_map_v1.pop_orgs, kubectl_manifest.pop_visitor_secrets, kubectl_manifest.pop_session_key, kubectl_manifest.pop_webhook_key, kubectl_manifest.pop_registry_token, kubectl_manifest.pop_turmeric_key, kubectl_manifest.pop_turmeric_token, kubectl_manifest.pop_nats_personal_cert, kubectl_manifest.pop_nats_events_cert, kubernetes_secret_v1.pop_fn_db_admin, kubernetes_job_v1.pop_fn_admin, kubectl_manifest.pop_data_template, kubectl_manifest.pop_data_nats_cert, kubernetes_job_v1.pop_fn_streams]
  name       = "pop"
  repository = "oci://${local.gitlab_registry_host}/so/pop/charts"
  chart      = "pop"
  version    = "0.1.0-g${local.pop_chart_release}"
  namespace  = local.pop_namespace
  wait       = true
  lifecycle {
    precondition {
      condition     = local.pop_api_image_tag != null && local.pop_origin_image_tag != null
      error_message = "Pin pop_api_image_tag and pop_origin_image_tag to the digests in pop CI image-digests.env before applying."
    }
  }
  # The chart sizes pop-clamd's readiness probe for a first-run freshclam
  # signature download+load: 30s initialDelay + 15s period × 40 failures
  # ≈ 630s, on top of the pre-install migration Job (CNPG bootstrap +
  # retries). 600s could mark a slow-but-healthy first install failed.
  timeout     = 1200
  max_history = 5
  values = [yamlencode({
    api = {
      image    = { repository = "registry.gitlab.home.shdr.ch/so/pop/pop-api", tag = local.pop_api_image_tag }
      replicas = 2
      port     = 8080
    }
    origin = {
      image    = { repository = "registry.gitlab.home.shdr.ch/so/pop/pop-origin", tag = local.pop_origin_image_tag }
      replicas = 2
      port     = 8080
    }
    # Review CF-VisitorE F2: one shared allowlist rendered as POP_CUSTOM_DOMAINS
    # for BOTH Deployments (api exchange/domain allowlist + origin public-host set).
    # `"*.home.shdr.ch"` enables first-class single-label LAN project domains
    # (e.g. `metatron.home.shdr.ch`); `pop-resolve` still hard-blocks
    # `pop.home.shdr.ch` and `*.pop.home.shdr.ch`.
    customDomains = ["shdr.ch", "attain.ing", "*.home.shdr.ch"]
    clamd = {
      image     = { repository = "clamav/clamav", tag = "1.4" }
      freshclam = { image = { repository = "clamav/clamav", tag = "1.4" } }
      port      = 3310
    }
    migration = { image = { repository = "registry.gitlab.home.shdr.ch/so/pop/pop-api", tag = local.pop_api_image_tag } }
    serviceAccount = {
      api    = { create = true, name = "pop-api" }
      origin = { create = true, name = "pop-origin" }
    }
    database = {
      api    = { secretName = kubernetes_secret_v1.pop_db_api.metadata[0].name }
      origin = { secretName = kubernetes_secret_v1.pop_db_origin.metadata[0].name }
    }
    awsRoleArn = {
      api    = format("arn:aws:iam::%s:role/pop-api", data.vault_kv_secret_v2.pop_ceph_account.data["account_id"])
      origin = format("arn:aws:iam::%s:role/pop-origin", data.vault_kv_secret_v2.pop_ceph_account.data["account_id"])
    }
    awsStsEndpoint = "https://s3.home.shdr.ch"
    webhookCIDRs   = local.pop_webhook_cidrs
    config = {
      webhookInternalAllow = "ntfy.home.shdr.ch,cicada.home.shdr.ch,cicada.cicada.svc.cluster.local"
      # `pop telemetry` / MCP telemetry_link: ClickHouse traces of the project's
      # origin spans; pop-api substitutes {project} and {deploy} (empty when
      # no deploy is given, which the `LIKE "{deploy}%"` match tolerates).
      grafanaExplore = local.pop_grafana_explore
    }
    orgs           = { configMap = "pop-orgs", mountPath = "/etc/pop/orgs", fileName = "pop-orgs.json" }
    sessionKey     = { secretName = "pop-session-key", mountPath = "/var/run/pop/session.key" }
    webhookKey     = { secretName = "pop-webhook-key", mountPath = "/var/run/pop/webhook.key" }
    visitorSecrets = { externalSecret = "pop-visitor-secrets", mountPath = "/var/run/pop/visitor" }
    otel = {
      endpoint           = local.pop_otel_endpoint
      resourceAttributes = "service.namespace=pop,deployment.environment=home"
    }
    internal = { port = 8081 }
    # Pop images (so/pop) and function components (so/pop-functions) are
    # public and pull anonymously. pop-api alone holds the so/pop-functions
    # token (pop-registry-token below) to push components and delete tags.
    podDisruptionBudget = { minAvailable = 1 }
    # Functions' own Postgres + NATS (pop_fn_data.tf, so/pop decisions §42–§45).
    fnData = {
      enabled    = local.pop_fn_data_enabled
      admin      = { secretName = kubernetes_secret_v1.pop_fn_db_admin.metadata[0].name, key = "uri" }
      key        = { secretName = "pop-fn-db-key", mountPath = "/var/run/pop/fn-db.key" }
      natsGrants = { configMap = "pop-fn-nats-grants", mountPath = "/etc/pop/fn-nats-grants" }
    }
    # pop `[db]`: one database per app environment (pop_data.tf).
    db = {
      enabled  = local.pop_data_stage == "enabled"
      template = "pop_template"
      api      = kubernetes_secret_v1.pop_data_admin.metadata[0].name
      origin   = kubernetes_secret_v1.pop_data_visitor.metadata[0].name
      # Jobs, NATS KV, uploads and search (pop_messaging.tf).
      nats = {
        url             = local.events_nats_url
        caConfigMap     = kubernetes_config_map_v1.pop_nats_ca.metadata[0].name
        accounts        = { for org in keys(local.pop_orgs) : org => "pop-data-nats-api-tls" }
        delphiMediaBase = local.pop_delphi_media_base
      }
      files     = true
      delphiUrl = local.pop_delphi_url
    }
    # pop-origin live streams (decisions §40): NATS over mTLS, one client cert
    # per granted account (pop_nats_personal_cert below). Off until
    # local.pop_edge_live (the chart before edge-live has no `live` values).
    live = {
      enabled        = local.pop_edge_live
      url            = local.events_nats_url
      ca             = { configMap = kubernetes_config_map_v1.pop_nats_ca.metadata[0].name, mountPath = "/var/run/pop/nats-ca" }
      credsMountPath = "/var/run/pop/nats"
      # `personal` serves session logs. An org's name serves its apps' KV and
      # presence with the POP_DATA identity (pop_messaging.tf).
      accounts = merge(
        { for org in keys(local.pop_orgs) : org => "pop-data-nats-origin-tls" },
        { personal = "pop-nats-personal-tls" },
      )
    }
    # pop-api platform Events NATS publisher (`POP` stream: `pop.<org>.feedback.submitted`).
    eventsBus = {
      enabled       = true
      url           = local.events_nats_url
      ca            = { configMap = kubernetes_config_map_v1.pop_nats_ca.metadata[0].name, mountPath = "/var/run/pop/events-nats-ca" }
      certSecret    = "pop-nats-events-tls"
      certMountPath = "/var/run/pop/events-nats"
    }
    # turmeric analytics + replay with pop as its edge (pop_turmeric.tf).
    turmeric = {
      enabled = true
      api     = local.pop_turmeric_api
      ingest  = local.pop_turmeric_ingest
      org     = "pop"
      token   = { secretName = "pop-turmeric-token", key = "token" }
      key     = { secretName = "pop-turmeric-key", mountPath = "/var/run/pop/turmeric.key" }
    }
  })]
}

resource "kubectl_manifest" "pop_visitor_secrets" {
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-visitor-secrets", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-visitor-secrets", creationPolicy = "Owner" }
      data = [
        { secretKey = "aether", remoteRef = { key = "pop/aether/visitor", property = "client_secret" } },
        { secretKey = "seven30", remoteRef = { key = "pop/seven30/visitor", property = "client_secret" } },
      ]
    }
  })
}

resource "random_bytes" "pop_session_key" {
  length = 32
}

resource "random_bytes" "pop_webhook_key" {
  length = 32
}

resource "vault_kv_secret_v2" "pop_session_key" {
  mount = local.openbao_kv_mount_path
  name  = "pop/session-key"
  data_json = jsonencode({
    key = random_bytes.pop_session_key.base64
  })
}

resource "vault_kv_secret_v2" "pop_webhook_key" {
  mount = local.openbao_kv_mount_path
  name  = "pop/webhook-key"
  data_json = jsonencode({
    key = random_bytes.pop_webhook_key.base64
  })
}

# GitLab project access token for so/pop-functions (Maintainer, `api` scope:
# GitLab grants registry delete only to Maintainer `api` tokens). Scoped to
# that registry-only project so pop-api can never touch pop's source. pop-api
# reads it as POP_REGISTRY_TOKEN_FILE (`<user>:<token>`) to push function
# components at upload and delete deploy tags in retention. Expires
# 2027-10-10 (GitLab's 1-year maximum): rotate in GitLab, then sops set.
resource "vault_kv_secret_v2" "pop_registry_token" {
  mount = local.openbao_kv_mount_path
  name  = "pop/registry-token"
  data_json = jsonencode({
    token = "${local.secrets["gitlab.pop_functions_registry_user"]}:${local.secrets["gitlab.pop_functions_registry_token"]}"
  })
}

moved {
  from = vault_kv_secret_v2.pop_registry_token[0]
  to   = vault_kv_secret_v2.pop_registry_token
}

moved {
  from = kubectl_manifest.pop_registry_token[0]
  to   = kubectl_manifest.pop_registry_token
}

resource "kubectl_manifest" "pop_registry_token" {
  depends_on = [vault_kv_secret_v2.pop_registry_token]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-registry-token", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-registry-token", creationPolicy = "Owner" }
      data = [
        { secretKey = "token", remoteRef = { key = "pop/registry-token", property = "token" } }
      ]
    }
  })
}

resource "kubectl_manifest" "pop_session_key" {
  depends_on = [vault_kv_secret_v2.pop_session_key]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-session-key", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-session-key", creationPolicy = "Owner" }
      data = [
        # No decodingStrategy here on purpose: OpenBao stores the base64 text
        # and BOTH pop-api and pop-origin read SESSION_KEY_FILE raw
        # (std::fs::read) and use it as an arbitrary-length HMAC key, so every
        # consumer derives identical MACs from the same 44 mounted bytes.
        { secretKey = "key", remoteRef = { key = "pop/session-key", property = "key" } }
      ]
    }
  })
}

resource "kubectl_manifest" "pop_webhook_key" {
  depends_on = [vault_kv_secret_v2.pop_webhook_key]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-webhook-key", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-webhook-key", creationPolicy = "Owner" }
      data = [
        # OpenBao stores random_bytes(...).base64 (44 chars); pop-api reads
        # WEBHOOK_KEY_FILE raw and AeadKey::from_bytes requires exactly 32
        # bytes, so ESO must base64-decode into the Secret.
        { secretKey = "key", remoteRef = { key = "pop/webhook-key", property = "key", decodingStrategy = "Base64" } }
      ]
    }
  })
}

resource "kubernetes_manifest" "pop_control_route" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "pop-control", namespace = local.pop_namespace }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default", sectionName = "http" }]
      hostnames  = ["pop.home.shdr.ch"]
      rules = [
        {
          # Bound MCP control-plane requests so a blackholed pop-api replica
          # fails in 30s instead of Envoy's 300s default stream timeout, while
          # leaving headroom for inline deploy_files / deploy_finalize calls.
          matches = [
            { path = { type = "PathPrefix", value = "/mcp" } },
            { path = { type = "PathPrefix", value = "/.well-known/oauth-protected-resource" } },
          ]
          timeouts    = { request = "30s", backendRequest = "30s" }
          backendRefs = [{ name = "pop-api", port = 8080 }]
        },
        {
          matches = [
            { path = { type = "Exact", value = "/v1" } },
            { path = { type = "PathPrefix", value = "/v1/" } },
            { path = { type = "PathPrefix", value = "/auth" } },
            { path = { type = "Exact", value = "/healthz" } },
          ]
          timeouts    = { request = "60s", backendRequest = "60s" }
          backendRefs = [{ name = "pop-api", port = 8080 }]
        },
        {
          matches     = [{ path = { type = "PathPrefix", value = "/" } }]
          timeouts    = { request = "30s", backendRequest = "30s" }
          backendRefs = [{ name = "pop-origin", port = 8080 }]
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "pop_sites_route" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "pop-sites", namespace = local.pop_namespace }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default", sectionName = "http" }]
      hostnames  = ["*.pop.home.shdr.ch"]
      rules = [
        {
          matches     = [{ path = { type = "PathPrefix", value = "/" } }]
          backendRefs = [{ name = "pop-origin", port = 8080 }]
        }
      ]
    }
  }
}

# Wildcard LAN custom-domain route for *.home.shdr.ch -> pop-origin. Per
# Gateway API precedence, exact service HTTPRoutes (grafana.home.shdr.ch, etc.)
# always take priority; any unmatched *.home.shdr.ch host falls through to
# pop-origin so new LAN custom-domain Pop sites work with zero Aether edits.
resource "kubernetes_manifest" "pop_lan_custom_domains_route" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "pop-lan-custom-domains", namespace = local.pop_namespace }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default", sectionName = "http" }]
      hostnames  = ["*.home.shdr.ch"]
      rules = [
        {
          matches     = [{ path = { type = "PathPrefix", value = "/" } }]
          backendRefs = [{ name = "pop-origin", port = 8080 }]
        }
      ]
    }
  }
}

# Public apex route for shdr.ch -> pop-origin (paired with the `shdrch-root`
# public listener in k8s-platform/gateway.tf and home_gateway_stack Caddyfile).
resource "kubernetes_manifest" "pop_shdrch_route" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata   = { name = "pop-shdrch", namespace = local.pop_namespace }
    spec = {
      parentRefs = [{ name = "main-gateway", namespace = "default", sectionName = "shdrch-root" }]
      hostnames  = ["shdr.ch"]
      rules = [
        {
          matches     = [{ path = { type = "PathPrefix", value = "/" } }]
          backendRefs = [{ name = "pop-origin", port = 8080 }]
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "pop_egress" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-egress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = {
        matchExpressions = [
          { key = "k8s:app.kubernetes.io/component", operator = "NotIn", values = ["clamd"] },
          # The wasmCloud hostgroup pods run untrusted user functions; they get
          # the narrow pop-hostgroup policy below instead of these
          # namespace-wide allowances (spec decision 1).
          { key = "k8s:wasmcloud.com/name", operator = "NotIn", values = ["hostgroup"] },
        ]
      }
      egress = [
        # Review CF-VisitorE F3: origin → pop-api-internal:8081 (session
        # redeem/exchange, forms, challenge) rides this rule. The api pods live
        # in-namespace (10.244/16, inside the excluded 10/8 below), so only an
        # identity-based toEndpoints rule can reach them.
        {
          toEndpoints = [{
            matchLabels = { "k8s:io.kubernetes.pod.namespace" = local.pop_namespace }
          }]
        },
        {
          toCIDRSet = [{
            cidr   = "0.0.0.0/0"
            except = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"]
          }]
          toPorts = [{ ports = [{ port = "80", protocol = "TCP" }, { port = "443", protocol = "TCP" }] }]
        },
        {
          toCIDRSet = [{ cidr = "10.0.2.2/32" }]
          toPorts   = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = "kube-system", "k8s:k8s-app" = "kube-dns" } }]
          toPorts     = [{ ports = [{ port = "53", protocol = "UDP" }, { port = "53", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = local.events_ns, "k8s:app.kubernetes.io/instance" = "aether-nats" } }]
          toPorts     = [{ ports = [{ port = "4222", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = "observability", "k8s:app.kubernetes.io/name" = "opentelemetry-collector" } }]
          toPorts     = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        # Cicada v2 Pop webhook intake (`POST /v1/sources/{source}/deliveries`).
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = local.cicada_ns, "k8s:app.kubernetes.io/name" = "cicada" } }]
          toPorts     = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
      ]
    }
  }
}

# The wasmCloud pop hostgroup runs untrusted user functions, so it gets its
# own narrow policy instead of pop-egress: kube-dns, the wasmCloud NATS
# lattice, the OTel collector, world 80/443 and — SNI-pinned — the home
# GitLab registry through the Caddy front (10.0.2.2, serverNames pattern from
# vcluster_network_policy.tf). Every other cluster and LAN destination stays
# denied unless aether adds it here explicitly.
resource "kubernetes_manifest" "pop_hostgroup" {
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-hostgroup", namespace = local.pop_namespace }
    spec = {
      # Pod labels the runtime-operator chart puts on hostgroup Deployments
      # (verified via helm template oci://ghcr.io/wasmcloud/charts/runtime-operator
      # --version 2.5.2: templates/runtime/deployment.yaml).
      endpointSelector = {
        matchLabels = {
          "k8s:wasmcloud.com/name"      = "hostgroup"
          "k8s:wasmcloud.com/hostgroup" = "pop"
        }
      }
      ingress = [
        # wasi:http invocations on the host HTTP port (hostGroups[].http.port):
        # pop-origin reaches functions through the selector-less function
        # Services (operator-managed EndpointSlices → host pods :9191).
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.pop_namespace
              "k8s:app.kubernetes.io/component" = "origin"
            }
          }]
          toPorts = [{ ports = [{ port = "9191", protocol = "TCP" }] }]
        },
        # pop-api calls the function that handles a job.
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.pop_namespace
              "k8s:app.kubernetes.io/component" = "api"
            }
          }]
          toPorts = [{ ports = [{ port = "9191", protocol = "TCP" }] }]
        },
        # Schedule CronJob pods (pop-api schedules.rs) curl the same Service
        # with X-Pop-Trigger: schedule. Their pod template carries no pop
        # labels, so the Job-controller-stamped job-name label is the only
        # selector they have; the pop-cron-* Jobs are the only long-lived Job
        # pods in this namespace.
        {
          fromEndpoints = [{
            matchExpressions = [{ key = "k8s:job-name", operator = "Exists" }]
          }]
          toPorts = [{ ports = [{ port = "9191", protocol = "TCP" }] }]
        },
      ]
      egress = [
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = "kube-system", "k8s:k8s-app" = "kube-dns" } }]
          toPorts = [{
            ports = [{ port = "53", protocol = "UDP" }, { port = "53", protocol = "TCP" }]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        # Shared `aether-nats` cluster (wasmCloud scheduler + isolated POP_DATA plane).
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = local.events_ns, "k8s:app.kubernetes.io/instance" = "aether-nats" } }]
          toPorts     = [{ ports = [{ port = "4222", protocol = "TCP" }] }]
        },
        # pop:postgres: the pop CNPG cluster. pg_hba confines every fn_* role
        # to its own database, so this reaches nothing else (pop_fn_data.tf).
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = local.pop_namespace, "k8s:cnpg.io/cluster" = local.pop_database_cluster } }]
          toPorts     = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
        # OTel collector for --wasi-otel function telemetry (gRPC + HTTP).
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = "observability", "k8s:app.kubernetes.io/name" = "opentelemetry-collector" } }]
          toPorts     = [{ ports = [{ port = "4317", protocol = "TCP" }, { port = "4318", protocol = "TCP" }] }]
        },
        # Public internet only; private/cluster ranges stay excluded.
        {
          toCIDRSet = [{
            cidr   = "0.0.0.0/0"
            except = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"]
          }]
          toPorts = [{ ports = [{ port = "80", protocol = "TCP" }, { port = "443", protocol = "TCP" }] }]
        },
        # The home Caddy front (10.0.2.2) restricted by SNI to the GitLab
        # registry plus GitLab itself: the registry's token realm is
        # https://gitlab.home.shdr.ch/jwt/auth, so an OCI pull (even an
        # anonymous one) needs both names. Every other LAN service behind the
        # same IP stays denied; per-function egress is still limited by
        # wasmCloud allowed_hosts.
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            serverNames = [local.pop_registry_host, "gitlab.home.shdr.ch"]
            ports       = [{ port = "443", protocol = "TCP" }]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_manifest" "pop_api_ingress" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-api-ingress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = {
        matchLabels = { "k8s:app.kubernetes.io/component" = "api" }
      }
      # Review CF-VisitorE F3: the internal listener (8081) is reachable ONLY
      # from the origin (session redeem/exchange, forms, challenge, manifests)
      # and, for scanned images alone, from Delphi.
      # Without this rule the pop-egress default-deny drops every such call and
      # every SSO login ends in 503 'pop-api unreachable'.
      ingress = [
        # The Cilium Gateway (entity "ingress", same pattern as assay.tf)
        # delivers HTTPRoute pop-control traffic — /v1, /auth, /mcp,
        # /healthz, /.well-known → pop-api:8080. Without this rule the policy's
        # default-deny drops every CLI, MCP, CI deploy and visitor SSO request.
        {
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        # Cicada control plane publishes design previews directly to pop-api:8080
        # (port 8081 stays restricted to pop-origin and Delphi /internal/media/.*).
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.cicada_ns
              "k8s:app.kubernetes.io/name"      = "cicada"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.pop_namespace
              "k8s:app.kubernetes.io/component" = "origin"
            }
          }]
          toPorts = [{ ports = [{ port = "8081", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "k8s:io.kubernetes.pod.namespace" = local.delphi_namespace
              "k8s:app.kubernetes.io/instance"  = "delphi"
            }
          }]
          toPorts = [{
            ports = [{ port = "8081", protocol = "TCP" }]
            rules = { http = [{ method = "GET", path = "/internal/media/.*" }] }
          }]
        },
      ]
    }
  }
}

resource "kubernetes_manifest" "pop_clamd_egress" {
  depends_on = [helm_release.pop]
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-clamd-egress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = {
        matchLabels = { "k8s:app.kubernetes.io/component" = "clamd" }
      }
      egress = [
        {
          toEndpoints = [{ matchLabels = { "k8s:io.kubernetes.pod.namespace" = "kube-system", "k8s:k8s-app" = "kube-dns" } }]
          toPorts = [{
            ports = [{ port = "53", protocol = "UDP" }, { port = "53", protocol = "TCP" }]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        {
          toFQDNs = [{ matchName = "database.clamav.net" }]
          toPorts = [{ ports = [{ port = "80", protocol = "TCP" }, { port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  }
}

data "vault_kv_secret_v2" "pop_ceph_account" {
  mount = local.openbao_kv_mount_path
  name  = "aether/ceph-rgw"
}
