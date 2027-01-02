# =============================================================================
# Cicada v3 — software factory server (sibling repo so/cicada)
# =============================================================================
# One distroless image (registry.gitlab.home.shdr.ch/so/cicada, built by CI on
# main): `/cicada serve` is the v3 console API, embedded `/ui` SPA, read-only
# `/mcp`, Daimyo executor call surface, and in-cluster `CicadaOrg` /
# `CicadaDelegation` CRD watcher. Workflow orchestration lives in Daimyo.
# Keel / roller stay off; roll out a verified digest through `cicada_image`.
#
# Storage: dedicated 2-instance CNPG cluster (`cicada-cnpg` in namespace
# `cicada`, continuous Barman S3 WAL archiving + daily backups via
# `cnpg_backups.tf`). Cicada v3 uses a fresh database (`cicada_v3`) on
# `cicada-cnpg`, leaving the v2 `cicada` database intact alongside the retired
# v1 archive `cicada` database on `daimyo-pg` (`kubectl_manifest.cicada_db`).

locals {
  # Pinned so/cicada main commit SHA whose CI published OCI charts
  # (`cicada` + `cicada-daimyo`) at version `0.1.0-g<sha>`.
  # 11622dd7 (pipeline 34033) rolls !225 (fail fast and bound retries on record-answer and block-external).
  # 8cf3a171 (pipeline 34073) rolls !226 (allowPushOptions: false on git-write grants in cicada-daimyo chart).
  # a31882c7 (pipeline 34099) rolls !227 (lead.reconsider -> moira/frontier + fallbacks; 3 ops -> moira/balanced).
  # a9f30a4f (pipeline 34181) rolls !228 (verified person boolean on /v4/intake/turn, p1/p3 decide + 6m timeout, fail-closed turn.onFailure).
  # ef4638af (pipeline 34193) rolls !229 (fix P0 intent-swarm.yaml Daimyo 422 on blocked_external timeout and requiredAction.repo schema).
  # b87bd940 (pipeline 34196) rolls !230 (separate runningSince, queuedSince, and silent-turn detection on Intents UI).
  # 6ae4fc22 (pipeline 34232) rolls !231 (skip queue-wait stuck diagnostics and dedupe shared failure signatures).
  # 7c42d228 (main pipeline 34314): !232 fix verification read model (answers, outcomeConfirmed, observed_at).
  # 5c2851fb (main pipeline 34411): !233/!234 grant grafana-ro_alerting_rules_read to lead/investigator/verifier/releaser.
  # 20c436fb (main pipeline 34531): !237 only expire turn hold under contention, FIFO merge queue by joined_at, shorter builder room_retry + ready-first preflight.
  # 1c73bdd0 (main pipeline 34546): accept the cluster issuer for service authentication.
  # c6c6e1f8 (main pipeline 34827): !240/!241 let repair plans move live checks of a merged group (also includes ea5d56f1).
  # 136d16cd rolls !242 (smaller assignments and review context).
  # 7ed984ef (main pipeline 35604): wraps model 5xx/429 retries across all 7 roles + failure.rs,
  # design-check infra error classification, Taste #1-#5 (domain artifacts, 3-direction gate, restraint,
  # taste_admissions feedback loop, house-taste.md removed, bundleVersion 28).
  # 0103dc47 (main pipeline 35728): design checks open Pop previews directly and report a page
  # that never loaded as a check error.
  # ec914aa6 (main pipeline 36305, build-image 141222, chart:publish 141224): carries 780ece16
  # (recheck and withdraw obsolete owner questions, unblocked by Daimyo 70a23bc9), #600 cicada-fix
  # (55424994), close settled stuck investigations (3fa962e8), missing deploy proof keeps work
  # (17ebcd00), MR own pipeline (3d3d4932), CI coverage (1c09050a), #602 plan gates (ec914aa6).
  # 13f5311d (main pipeline 36396, build-image 141667, chart:publish 141669): !289 stops repeating
  # refused Daimyo upgrade/execution calls every 2 min (backs off until view changes or 15 min)
  # and logs the refusal reason once per reason.
  # 3cfb8afc (main pipeline 36451, build-image 142025, build-design-image 142026, chart:publish 142027):
  # carries !285 (#555 close stale & duplicate owner questions; migrations 0024, 0025), !283 (design
  # resume, 64 KiB stdout truncation fix, perf(design) in design image), and !248 (#617 scope
  # awaitingOwnerApproval strictly to target intent; migration 0027).
  # 157e2ded (main pipeline 36462, build-image 142083, chart:publish 142085): !284 (#411) rebuilds
  # large or collapsed MR file diffs that GitLab lists without text, so reviews can be recorded.
  # 1f5f1d45 (main pipeline 36468, build-image 142119, build-design-image 142120, chart:publish
  # 142121): carries cicada-fix (!282: retry and classify temporary journal transfer failures,
  # record why a replacement Builder starts) and !286 (rebuild omitted GitLab diffs). No new
  # migrations or chart template/value changes. !289 is in since 13f5311d.
  # 8f6c462f (main pipeline 36482, build-image 142212, chart:publish 142214): !288 keeps the policy
  # registry when a GitLab listing or status write fails after a good Kubernetes read, so Grafana
  # alerts stay accepted. No new migrations or chart template/value changes.
  # e0eac5e9 (main pipeline 36864, build-image 144591, build-design-image 144592, chart:publish 144593):
  # carries !296 (designer containment: blocked_external, 1h/2h/2h deadlines, per-op maxTurns/childMaxTurns;
  # bundleVersion 30 -> 31), !299 (coalesce intent.replan & handle transitional states), e0e39ee5,
  # Renovate digest updates, and !300 (declarative [design.preview] contract, /v4/effects/publish-preview,
  # migration 0028_design_candidates.sql; unblocked by so/aether!929 CICADA_POP_* OIDC env vars).
  # 6446cd55 (main pipeline 37037, build-image 145418, build-design-image 145419, chart:publish 145420):
  # carries !303 (merge of !298): Cicada starts Triage again for a saved alert after a failed start,
  # without a Grafana resend and never twice for one alert. Migration 0029_episode_starts.sql is
  # additive and runs on serve start. No new env vars or chart template/value changes.
  # 08b408d0 (main pipeline 37053, build-image 145506, build-design-image 145507, chart:publish 145508):
  # carries !301 (lease recovery: a write turn starts only after the branch lease grant, and a Builder or
  # Designer without the lease gets a new one without a Lead replan) and keeps !303 (alert Triage
  # recovery, migration 0029_episode_starts.sql). No new env vars or chart values. sandboxes.*.image and
  # bundleVersion 31 stay unchanged because no file under design/ changed.
  # b916b42a (main pipeline 37237, build-image 146457, build-design-image 146458, chart:publish 146459):
  # !309 gives new human MR reviews 3 days so the run outlasts a 2-day wait for an agent.
  # !297 updates the default server image tag, which Aether overrides. No new environment variables
  # or chart values are required. Sandbox images and bundleVersion 31 stay unchanged.
  # a58ac27a (main pipeline 37617, build-image 148480, chart:publish 148482):
  # adds read-only `investigator-agy` on `gemini-4-neon-high` (max 2 in intent-swarm, max 1/wave in
  # controller.json) with Molecule failover and evidence/finding auth support. No migrations or new
  # env vars; sandbox images and bundleVersion 31 stay unchanged.
  # a543dd6e (main pipeline 37648, build-image 148626, chart:publish 148628):
  # a stuck report names the causes of the four latest consecutive platform waits (intent-swarm and
  # /v4/effects/report-stuck). No migrations, new env vars or chart value changes. sandboxes.*.image
  # and bundleVersion 31 stay unchanged.
  # 949d7121 (main pipeline 37931, build-image 150144, chart:publish 150146):
  # adds read-only `reviewer-agy` on `gemini-4-neon-xhigh` (max 3 reviewer/specialist in intent-swarm,
  # max 1/wave in controller.json) with Molecule failover and review/challenge/lens auth support.
  # No migrations or new env vars; sandboxes.*.image and bundleVersion 31 stay unchanged.
  # b3387509 (main pipeline 38066, build-image 150768, chart:publish 150770)
  # directs investigators to Sourcegull before cloning. It also sets role turn limits,
  # coalesces stuck reports and checks CI receipts before starting a release verifier.
  # No migrations or new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # 5cf6fec8 (main pipeline 38155, build-image 151157, chart:publish 151159)
  # rolls per-operation harness.systemPrompt splits for lead, reviewer (incl.
  # audit-release), and investigator (so/cicada !340; daimyo 1cc148b0 CRD is live),
  # plus bot mr.merged forwarding, LF-only diff approval, and console read retention.
  # No migrations or new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # a252e7b3 (main pipeline 38231, build-image 151419, chart:publish 151421)
  # restores per-operation prompts onto *-agy agents (so/cicada !358; agy harness
  # does not yet consume operations[].harness.systemPrompt), plus intent-814 gate
  # test and intent-680 Builder/Lead/Reviewer deadline linking & request naming.
  # No migrations or new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # 47fe0f8d (main pipeline 38269, build-image 151557, chart:publish 151559)
  # adds plan-refusal retention (bc4ef337) and !337 merge-queue hardening: turn
  # backoff on repeated fault yields/prep-hold expiries (migration
  # 0030_merge_turn_backoff.sql), removal of cross-revision reuse and
  # CICADA_REUSE_REPOS, GitLab merge-settings validation (replacing
  # CICADA_SEMI_LINEAR_REPOS), and mandatory impact + saved-plan checks.
  # No new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # b64ed536 (main pipeline 38286, build-image 151666, chart:publish 151668)
  # carries !354 (default-off ForgeAdapter/alpha-prime lander core) and !356
  # (cicada-human-mr rechecks prepare-human-review before retries, defers
  # missing_head_sha/unknown up to 4x, docs per-role maxTurns caps).
  # No migrations or new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # 26f66d30 (main pipeline 38354, build-image 152057, chart:publish 152059)
  # carries e8d8992e (alpha-prime GitLabForgeAdapter), f7d0347c (!362 human-mr
  # cancel/bot-close), and 26f66d30 (isolated clone-free bounded audit-release:
  # reviewer.auditing drops git-read, omits repository skill, deadline 15m,
  # maxTurns 25 / childMaxTurns 5).
  # 5c0dbc57 (main pipeline 38433, build-image 152403, chart:publish 152405)
  # adds typed preMergeChecks proof sources (ci | static | runtime, default ci)
  # so static pin/diff checks pass audit-release with evidenceKind=static and
  # all-runtime groups skip auditing straight to verifying.
  # No migrations or new env vars. Sandbox images and bundleVersion 31 stay unchanged.
  # faaf0964 (main pipeline 38483, build-image 152645, chart:publish 152647)
  # merges !363: removes all CICADA_ALPHA_PRIME_* env vars, ships digest-pinned
  # debian:bookworm-slim with git 2.39.5 (UID 65532), zero-config runtime wiring,
  # and staged merge_with_alpha_prime (merge_set stays on legacy until canaries pass).
  # 7f3a908d (main pipeline 38524, build-image 152822, chart:publish 152824)
  # merges !366 (Draft landing MR, deterministic C, Review::people alignment,
  # fast path, owner-approval carry-over, design-tmp 1Gi) and !367 (global
  # zero-config cutover of merge_set to alpha-prime + proof-preserving
  # landing_waiting state).
  # f62cdad7 (main pipeline 38644, build-image 153352, chart:publish 153354)
  # merges !368 (GitLab bridge trigger jobs + same-project downstream child
  # pipeline visibility across ci_evidence, failed_jobs, pipeline_job_summaries,
  # and MCP ci_status/ci_pipelines_list with callable child job IDs for
  # ci_job_log) and rolls cicada-daimyo chart (optional modelBudgetUsd from !364,
  # bundleVersion 32; unblocked by daimyo 06f15f64 via helm_release.daimyo
  # depends_on). No migrations or new env vars; sandbox images unchanged.
  cicada_release        = "f62cdad7f25c1ebbf1068838af999f61ec72d535"
  cicada_daimyo_release = "f62cdad7f25c1ebbf1068838af999f61ec72d535"
  cicada_image_repo     = "registry.gitlab.home.shdr.ch/so/cicada"
  cicada_image_digest   = "sha256:e5e19a165a72dda71c7d5c7209a3ad4762d6b3afb86e6528640cd451eabd04b9"
  cicada_image          = "${local.cicada_image_repo}@${local.cicada_image_digest}"

  cicada_ns            = local.namespaces["cicada"]
  cicada_host          = "cicada.home.shdr.ch"
  cicada_port          = 8080
  cicada_cnpg          = "cicada-cnpg"
  cicada_database      = "cicada"
  cicada_v3_database   = "cicada_v3"
  cicada_database_user = "cicada"
  cicada_db_host       = "${local.cicada_cnpg}-rw.${local.cicada_ns}.svc.cluster.local"
  cicada_registry_host = "registry.gitlab.home.shdr.ch"

  # Realm that signs operator and service tokens. A `CicadaOrg` principal
  # matches only when its issuer is the one the server verifies against.
  cicada_operator_issuer = "https://auth.shdr.ch/realms/aether"

  cicada_labels = {
    "app.kubernetes.io/name"       = "cicada"
    "app.kubernetes.io/part-of"    = "cicada"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
}

# Operator-written runtime credentials in OpenBao, read at plan time.
# Required keys in `kv/cicada/gitlab`:
#   - `token`: personal access token `cicada-lander` of GitLab user `cicada`
#     (api scope; Maintainer of groups `so` and `seven30`).
#   - `client_secret`: Keycloak confidential client secret for `cicada`
#     (`tofu -chdir=tofu/identity output -raw keycloak_cicada_client_secret`).
# Pop publishing uses per-org `cicada-pop-publisher` OIDC credentials from
# `identity.tfstate` (wired below) rather than a static `pop_token`.
# Retired v1 key `webhook_token` is no longer read or mounted (v1 GitLab
# project webhooks are removed at cutover; forge events arrive via NATS
# `GITLAB` stream).
data "vault_kv_secret_v2" "cicada_gitlab" {
  mount = "kv"
  name  = "cicada/gitlab"
}

# =============================================================================
# Dedicated Postgres (CNPG) — Cicada v2 ledger (`cicada-cnpg`)
# =============================================================================
# Single-instance PostgreSQL 17.9 in namespace `cicada` with continuous Barman
# S3 WAL archiving and daily backups (`cnpg_backups.tf`). Independent of
# `daimyo-pg` per §7.2 so a Daimyo outage never blocks Cicada ledger reads or
# intake.

resource "random_password" "cicada_cnpg_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "cicada_cnpg_app" {
  metadata {
    name      = "${local.cicada_cnpg}-app"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = local.cicada_database_user
    password = random_password.cicada_cnpg_password.result
  }
}

resource "kubectl_manifest" "cicada_cnpg_cluster" {
  depends_on = [
    kubectl_manifest.cnpg_barman_object_store["cicada"],
    kubernetes_secret_v1.cicada_cnpg_app,
  ]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.cicada_cnpg
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = merge({
      # 2 instances with switchover + required per-host anti-affinity
      # (2026-12-26; eliminates SPOF; matches orion-cnpg HA pattern).
      instances             = 2
      primaryUpdateMethod   = "switchover"
      primaryUpdateStrategy = "unsupervised"
      priorityClassName     = "aether-app"
      smartShutdownTimeout  = local.cnpg_smart_shutdown_timeout
      enablePDB             = !local.cnpg_node_maintenance
      imageName             = lookup(local.aether_postgres_images, "cicada", "ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:4c7059a6c3e560e40347075e8a929c6a62aa3ca87daa0b7d53129f90212de6d5")
      affinity = merge(local.off_arm_pool, {
        enablePodAntiAffinity = true
        podAntiAffinityType   = "required"
        topologyKey           = "kubernetes.io/hostname"
      })
      # 512Mi request keeps cicada-cnpg-1 schedulable on talos-niobe (~1.78GiB
      # free after +256Mi) while 2Gi limit supports shared_buffers=512MB.
      resources = {
        requests = { cpu = "100m", memory = "512Mi" }
        limits   = { memory = "2Gi" }
      }
      storage = {
        size         = "20Gi"
        storageClass = local.cnpg_storage_class
      }
      postgresql = merge(try(local.pg19_cluster_overrides["cicada"].postgresql, {}), {
        # Keepalives drop dead advisory-lock holders (ReconcilerLock) in ~90s
        # instead of 2h; idle-in-transaction bounds leaked transactions.
        # P0 tuning (2026-12-26): fix effective_cache_size (was PG default 4GB
        # > 1Gi limit), random_page_cost (was 4.0 HDD default), wal_buffers
        # (was 4MB, 1.12M overflows), wal_compression=zstd (70.6% FPI WAL),
        # wal_level=replica (0 logical slots/pubs/subs), I/O timing + slow/temp/
        # autovacuum logging, and disable unused extension overhead
        # (pgsentinel_pgssh, pg_lattice observer/worker, pg_trickle). Global
        # statement_timeout/lock_timeout stay unset to avoid interrupting DDL
        # migrations; bound advisory locks per-TX in so/cicada with SET LOCAL.
        parameters = merge(local.pg19_configs["cicada"].parameters, {
          tcp_keepalives_idle                 = "60"
          tcp_keepalives_interval             = "10"
          tcp_keepalives_count                = "3"
          idle_in_transaction_session_timeout = "60000"
          shared_buffers                      = "512MB"
          effective_cache_size                = "1536MB"
          random_page_cost                    = "1.1"
          wal_buffers                         = "16MB"
          wal_compression                     = "zstd"
          wal_level                           = "replica"
          track_io_timing                     = "on"
          track_wal_io_timing                 = "on"
          log_min_duration_statement          = "250ms"
          log_temp_files                      = "0"
          log_autovacuum_min_duration         = "1000ms"
          "pgsentinel_pgssh.enable"           = "off"
          "lattice.observer_enabled"          = "off"
          "lattice.worker_enabled"            = "off"
          "pg_trickle.enabled"                = "off"
        })
        # A commit waits for the healthy copy, so a failover does not discard
        # confirmed rows. Limit: when the copy is unhealthy, CloudNativePG
        # removes it and writes continue on the primary alone. A later failover
        # can then still lose those writes. Removal follows Pod readiness
        # (pg_isready by default), not the replication link: writes pause until
        # removal, and a copy that stays Ready but stops streaming keeps them
        # paused.
        synchronous = {
          method         = "any"
          number         = 1
          dataDurability = "preferred"
        }
      })
      plugins = local.cnpg_plugin_specs["cicada"]
      bootstrap = {
        initdb = {
          database = local.cicada_database
          owner    = local.cicada_database_user
          secret   = { name = kubernetes_secret_v1.cicada_cnpg_app.metadata[0].name }
        }
      }
      }, contains(keys(local.aether_postgres_images), "cicada") ? {
      imagePullSecrets = [{ name = kubernetes_secret_v1.cicada_registry.metadata[0].name }]
    } : {})
  })

  lifecycle {
    prevent_destroy = true
  }
}

# Clean Cicada v3 database on `cicada-cnpg` (preserves v2 `cicada` DB intact).
resource "kubectl_manifest" "cicada_v3_db" {
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "cicada-v3-db"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = merge({
      name    = local.cicada_v3_database
      owner   = local.cicada_database_user
      cluster = { name = local.cicada_cnpg }
    }, length(module.pg19["cicada"].extensions) > 0 ? { extensions = module.pg19["cicada"].extensions } : {})
  })
}

# =============================================================================
# Retired v1 archive database on daimyo-pg (RETAINED — DO NOT DELETE)
# =============================================================================
# Kept in place as the read-only v1 archive per §7.3 #4. Cicada v2 never
# connects here; `cicada_db_credentials` and `cicada_db` remain untouched.

resource "random_password" "cicada_db_password" {
  length  = 32
  special = false
}

# basic-auth: CNPG managed.roles reads username/password (v1 archive role).
resource "kubernetes_secret_v1" "cicada_db_credentials" {

  metadata {
    name      = "cicada-db-credentials"
    namespace = local.daimyo_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/basic-auth"

  data = {
    username = "cicada"
    password = random_password.cicada_db_password.result
  }
}

resource "kubectl_manifest" "cicada_db" {
  depends_on = [kubernetes_secret_v1.cicada_db_credentials]

  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Database"
    metadata = {
      name      = "cicada-db"
      namespace = local.daimyo_ns
    }
    spec = {
      name    = "cicada"
      owner   = "cicada"
      cluster = { name = "daimyo-pg" }
    }
  })
}

# =============================================================================
# Registry pull secret & step-ca NATS mTLS certificates
# =============================================================================

resource "kubernetes_secret_v1" "cicada_registry" {

  metadata {
    name      = "cicada-registry"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.cicada_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

resource "kubernetes_config_map_v1" "cicada_step_ca_root" {
  metadata {
    name      = "step-ca-root"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "cicada_step_ca_provisioner" {
  metadata {
    name      = "step-ca-provisioner"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "cicada_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.cicada_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.cicada_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.cicada_ns
        }
      }
    }
  })
}

# Dedicated 24h auto-rotated mTLS client cert for Cicada's durable pull
# consumer on the `EVENTS` account (`GITLAB` stream, §7.2, §8.8).
resource "kubectl_manifest" "cicada_nats_events_cert" {
  depends_on = [kubectl_manifest.cicada_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "cicada-nats-events-tls"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      secretName  = "cicada-nats-events-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "cicada-nats-events"
      uris       = [local.events_nats_cicada_events_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Per-org 24h auto-rotated mTLS client certs for Cicada's durable pull
# consumers on Daimyo's `TASKS-<org>` streams (§3.2).
resource "kubectl_manifest" "cicada_nats_org_cert" {
  for_each   = toset(local.daimyo_cicada_orgs)
  depends_on = [kubectl_manifest.cicada_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "cicada-nats-org-${each.key}-tls"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      secretName  = "cicada-nats-org-${each.key}-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "cicada-nats-org-${each.key}"
      uris       = [local.events_nats_cicada_org_uris[each.key]]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# =============================================================================
# Cicada v3 CRDs, initial CicadaOrg, and OpenBao executor secret
# =============================================================================

resource "kubectl_manifest" "cicada_org_crd" {
  yaml_body         = file("${path.module}/cicada-crds/cicada-orgs.yaml")
  server_side_apply = true
  force_conflicts   = true
}

resource "kubectl_manifest" "cicada_delegation_crd" {
  yaml_body         = file("${path.module}/cicada-crds/cicada-delegations.yaml")
  server_side_apply = true
  force_conflicts   = true
}

resource "kubectl_manifest" "cicada_org_personal" {
  depends_on = [kubectl_manifest.cicada_org_crd]

  yaml_body = yamlencode({
    apiVersion = "cicada.shdr.ch/v1alpha1"
    kind       = "CicadaOrg"
    metadata = {
      name   = "personal"
      labels = local.cicada_labels
    }
    spec = {
      org              = "personal"
      forge            = "gitlab"
      aetherRepo       = "so/aether"
      aetherTargetPath = "tofu/k8s-apps/cicada.tf"
      trust = {
        principals = {
          # Metatron submits briefs and reads its own results. `produce` only:
          # no operator control and no default delegation.
          #
          # In-cluster callers use projected ServiceAccount tokens (audience
          # `cicada-services`), so that is the primary identity. The Keycloak
          # identity stays for the Metatron that still sends it. Foundry and
          # Beacon have no service-intake binding.
          "service:metatron" = {
            issuer  = "https://oidc.k8s.home.shdr.ch"
            subject = "system:serviceaccount:metatron:metatron"
            additionalIdentities = [{
              issuer  = local.cicada_operator_issuer
              subject = local.metatron_sa_sub
            }]
            allow = ["produce"]
          }
        }
      }
    }
  })
}

# Delegate GitLab group `so` (74) to `personal` with zero per-repo onboarding:
# agents can read, plan, branch, test, open MRs, and review any `so/*` repo.
# `merge` is granted in the delegation ceiling, so Cicada merges verified low-
# and medium-risk releases by itself and asks the owner about the rest. A repo
# opts out with `auto_land = false` in `.cicada/workflow.toml`. `deploy` remains
# gated.
resource "kubectl_manifest" "cicada_delegation_personal_so" {
  depends_on = [
    kubectl_manifest.cicada_delegation_crd,
    kubectl_manifest.cicada_org_personal,
  ]

  yaml_body = yamlencode({
    apiVersion = "cicada.shdr.ch/v1alpha1"
    kind       = "CicadaDelegation"
    metadata = {
      name   = "personal-so"
      labels = local.cicada_labels
    }
    spec = {
      org               = "personal"
      forge             = "gitlab"
      groupId           = 74
      groupPath         = "so"
      defaultDelegation = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    }
  })
}

resource "kubectl_manifest" "cicada_org_seven30" {
  depends_on = [kubectl_manifest.cicada_org_crd]

  yaml_body = yamlencode({
    apiVersion = "cicada.shdr.ch/v1alpha1"
    kind       = "CicadaOrg"
    metadata = {
      name   = "seven30"
      labels = local.cicada_labels
    }
    spec = {
      org              = "seven30"
      forge            = "gitlab"
      aetherRepo       = "so/aether"
      aetherTargetPath = "tofu/k8s-apps/cicada.tf"
    }
  })
}

# Delegate GitLab group `seven30` (79) to `seven30` with zero per-repo
# onboarding: agents can read, plan, branch, test, open merge requests, and
# review in `seven30/*` repositories. `merge` is granted in the delegation
# ceiling, so Cicada merges verified low- and medium-risk releases by itself
# and asks the owner about the rest. A repository opts out with
# `auto_land = false` in `.cicada/workflow.toml`, and `deploy` remains gated.
# A repository needs a policy file that Cicada can read, or no policy file.
resource "kubectl_manifest" "cicada_delegation_seven30" {
  depends_on = [
    kubectl_manifest.cicada_delegation_crd,
    kubectl_manifest.cicada_org_seven30,
  ]

  yaml_body = yamlencode({
    apiVersion = "cicada.shdr.ch/v1alpha1"
    kind       = "CicadaDelegation"
    metadata = {
      name   = "seven30"
      labels = local.cicada_labels
    }
    spec = {
      org               = "seven30"
      forge             = "gitlab"
      groupId           = 79
      groupPath         = "seven30"
      defaultDelegation = ["read", "observe", "produce", "exercise", "review", "write_branch", "merge"]
    }
  })
}

# RETIRED: Cicada workflows and machines now authenticate with per-org Daimyo
# ES256 taskTokens (`aud: cicada-effects`, `purpose: call`). Retained temporarily
# for patch-mode apply compatibility; remove via `yuba reconcile`.
resource "random_password" "cicada_executor_token" {
  length  = 48
  special = false
}

resource "vault_kv_secret_v2" "daimyo_cicada_executor" {
  mount = "kv"
  name  = "orgs/personal/cicada-executor"
  data_json = jsonencode({
    token = random_password.cicada_executor_token.result
  })
}

# =============================================================================
# Runtime configuration & secrets
# =============================================================================

resource "kubernetes_secret_v1" "cicada_secrets" {

  metadata {
    name      = "cicada-secrets"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "Opaque"

  data = {
    DATABASE_URL                               = "postgres://${local.cicada_database_user}:${random_password.cicada_cnpg_password.result}@${local.cicada_db_host}:5432/${local.cicada_v3_database}?sslmode=disable"
    CICADA_LISTEN                              = "0.0.0.0:${local.cicada_port}"
    CICADA_GITLAB_URL                          = "https://gitlab.home.shdr.ch"
    CICADA_GITLAB_TOKEN                        = data.vault_kv_secret_v2.cicada_gitlab.data["token"]
    CICADA_DAIMYO_ISSUER_BASE                  = "https://daimyo.home.shdr.ch"
    CICADA_DAIMYO_URL                          = "http://daimyo-api.daimyo-system.svc.cluster.local"
    CICADA_DAIMYO_TOKEN_URL                    = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
    CICADA_DAIMYO_CLIENT_ID                    = "cicada"
    CICADA_DAIMYO_CLIENT_SECRET                = data.vault_kv_secret_v2.cicada_gitlab.data["client_secret"]
    CICADA_OPERATOR_ISSUER                     = local.cicada_operator_issuer
    CICADA_SERVICE_ISSUER                      = "https://oidc.k8s.home.shdr.ch"
    CICADA_OPERATOR_CLIENT_ID                  = "cicada-operator"
    CICADA_OPERATOR_DISCOVERY_CLIENTS          = "meridian-exchange"
    CICADA_OPERATOR_DISCOVERY_SERVICE_ACCOUNTS = "service-account-meridian-exchange"
    CICADA_POP_DOMAIN                          = "pop.home.shdr.ch"
    CICADA_POP_API_URL                         = "http://pop-api.${local.pop_namespace}.svc.cluster.local:8080"
    CICADA_POP_AETHER_TOKEN_URL                = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
    CICADA_POP_AETHER_CLIENT_ID                = "cicada-pop-publisher"
    CICADA_POP_AETHER_CLIENT_SECRET            = local.cicada_pop_publisher_aether_client_secret
    CICADA_POP_SEVEN30_TOKEN_URL               = "https://auth.shdr.ch/realms/seven30/protocol/openid-connect/token"
    CICADA_POP_SEVEN30_CLIENT_ID               = "cicada-pop-publisher"
    CICADA_POP_SEVEN30_CLIENT_SECRET           = local.cicada_pop_publisher_seven30_client_secret
    CICADA_DESIGN_DESKPLANE_URL                = "http://deskplane.deskplane.svc.cluster.local"
    CICADA_GRAFANA_WEBHOOK_SECRET              = local.cicada_grafana_webhook_secret
    CICADA_AUGUR_MODE                          = "live"
    CICADA_NATS_URL                            = local.events_nats_url
    OTEL_EXPORTER_OTLP_ENDPOINT                = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
    OTEL_EXPORTER_OTLP_PROTOCOL                = "http/protobuf"
  }
}

# =============================================================================
# OCI Helm Releases: control plane (`cicada`) + Daimyo CRs (`cicada-daimyo`)
# =============================================================================

resource "helm_release" "cicada" {
  depends_on = [
    kubernetes_secret_v1.cicada_secrets,
    kubernetes_secret_v1.cicada_registry,
    kubectl_manifest.cicada_v3_db,
    kubectl_manifest.cicada_org_crd,
    kubectl_manifest.cicada_delegation_crd,
    kubectl_manifest.cicada_org_personal,
    kubectl_manifest.cicada_org_seven30,
    kubectl_manifest.cicada_nats_org_cert,
  ]

  name             = "cicada"
  namespace        = local.cicada_ns
  repository       = "oci://${local.cicada_registry_host}/so/cicada/charts"
  chart            = "cicada"
  version          = "0.1.0-g${local.cicada_release}"
  create_namespace = false
  skip_crds        = true
  wait             = true
  atomic           = true
  timeout          = 300
  max_history      = 5

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.cicada_release))
      error_message = "cicada_release must be the full commit sha so/cicada CI published OCI charts for."
    }
  }

  values = [yamlencode({
    replicaCount      = 1
    image             = { repository = local.cicada_image_repo, tag = local.cicada_image_digest, pullPolicy = "IfNotPresent" }
    imagePullSecrets  = [{ name = kubernetes_secret_v1.cicada_registry.metadata[0].name }]
    envFromSecretName = kubernetes_secret_v1.cicada_secrets.metadata[0].name
    podAnnotations    = { "aether.shdr.ch/env-sha" = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.cicada_secrets.data))) }
    serviceAccount    = { create = true, name = "cicada", automountServiceAccountToken = true }
    rbac              = { create = true }
    service           = { type = "ClusterIP", port = local.cicada_port }
    resources         = { requests = { cpu = "50m", memory = "128Mi" }, limits = { cpu = "1", memory = "512Mi" } }
    httpRoute = {
      enabled   = true
      hostnames = [local.cicada_host]
    }
    networkPolicy = {
      enabled                = true
      daimyoNamespace        = local.daimyo_ns
      allowedTaskNamespaces  = [for org in local.daimyo_cicada_orgs : "${org}-tasks"]
      observabilityNamespace = "observability"
      metatronNamespace      = local.metatron_ns
      grafanaNamespace       = local.namespaces["grafana"]
      popNamespace           = local.pop_namespace
      meridianNamespace      = local.meridian_namespace
    }
    natsBridge = {
      enabled             = true
      caConfigMapName     = kubernetes_config_map_v1.cicada_step_ca_root.metadata[0].name
      eventsTlsSecretName = "cicada-nats-events-tls"
      orgs = [
        for org in local.daimyo_cicada_orgs : {
          name          = org
          tlsSecretName = "cicada-nats-org-${org}-tls"
        }
      ]
    }
  })]
}

# =============================================================================
# One-shot proof: a real design check after both browser repairs are live
# =============================================================================

# Runs once, then stays as evidence. The image digest and the candidate are
# literals and later changes are ignored, so a later release never repeats it.
# The server deletes its Deskplane session after the check. The proof that the
# session used the new browser is therefore its start time (this Job's log)
# after both releases became ready (this Job's creation time).
resource "kubernetes_job_v1" "cicada_design_probe" {
  depends_on = [helm_release.deskplane, helm_release.cicada]

  metadata {
    name      = "cicada-design-probe-429"
    namespace = local.cicada_ns
    # Not the `cicada` name: the chart's Service and ingress policy select it.
    labels = {
      "app.kubernetes.io/name"       = "cicada-design-probe"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
    annotations = {
      "aether.shdr.ch/headless-chromium-tag"       = local.deskplane_headless_chromium_tag
      "aether.shdr.ch/deskplane-release-revision"  = tostring(helm_release.deskplane.metadata.revision)
      "aether.shdr.ch/deskplane-release-unix-time" = tostring(helm_release.deskplane.metadata.last_deployed)
    }
  }

  wait_for_completion = false

  spec {
    backoff_limit = 0

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "cicada-design-probe"
        }
      }

      spec {
        restart_policy                  = "Never"
        automount_service_account_token = false
        enable_service_links            = false

        image_pull_secrets {
          name = kubernetes_secret_v1.cicada_registry.metadata[0].name
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "design-check"
          image = "registry.gitlab.home.shdr.ch/so/cicada@sha256:e8f978a6818ee4037081aad83a4f0e053196de7c733f38d7aa30981478e0708f"
          args = [
            "design-check",
            "--candidate",
            jsonencode({
              previewUrl = "https://4iq5nrxy--metatron-ui.pop.home.shdr.ch/"
              headSha    = "4319b46dae2cc2ed66d5c2775eeef5073e0c82f9"
              routes     = ["/?state=accepted"]
            }),
          ]

          dynamic "env" {
            for_each = toset([
              "CICADA_DAIMYO_CLIENT_ID",
              "CICADA_DAIMYO_CLIENT_SECRET",
              "CICADA_DAIMYO_TOKEN_URL",
              "CICADA_DAIMYO_URL",
              "CICADA_DESIGN_DESKPLANE_URL",
              "CICADA_POP_DOMAIN",
            ])
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.cicada_secrets.metadata[0].name
                  key  = env.value
                }
              }
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          volume_mount {
            name       = "design-tmp"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "step-ca"
            mount_path = "/var/run/cicada/nats/ca"
            read_only  = true
          }
        }

        volume {
          name = "design-tmp"
          empty_dir {
            size_limit = "256Mi"
          }
        }
        volume {
          name = "step-ca"
          config_map {
            name = kubernetes_config_map_v1.cicada_step_ca_root.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations, spec]
  }
}

# =============================================================================
# One-shot proof: both headless browser types load a Pop preview without QUIC
# =============================================================================

# Runs once per browser catalog entry, then stays as evidence, like the probe
# above. The Job's exit code does not prove a page load: a 404 or a wrong
# revision also exits zero. Only the final JSON verdict proves it: "passed"
# true, "files" and "pages" at least 1 and the candidate "headSha". previewUrl
# is the requested state itself, because design-check opens it before the routes.
resource "kubernetes_job_v1" "cicada_design_probe_855" {
  for_each = {
    tunnel     = "headless-chromium-tunnel"
    restricted = "headless-chromium"
  }

  depends_on = [helm_release.deskplane, helm_release.cicada]

  metadata {
    name      = "cicada-design-probe-855-${each.key}"
    namespace = local.cicada_ns
    # Not the `cicada` name: the chart's Service and ingress policy select it.
    labels = {
      "app.kubernetes.io/name"       = "cicada-design-probe"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
    annotations = {
      "aether.shdr.ch/headless-chromium-tag"       = local.deskplane_headless_chromium_tag
      "aether.shdr.ch/deskplane-release-revision"  = tostring(helm_release.deskplane.metadata.revision)
      "aether.shdr.ch/deskplane-release-unix-time" = tostring(helm_release.deskplane.metadata.last_deployed)
    }
  }

  wait_for_completion = false

  spec {
    backoff_limit = 0

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "cicada-design-probe"
        }
      }

      spec {
        restart_policy                  = "Never"
        automount_service_account_token = false
        enable_service_links            = false

        image_pull_secrets {
          name = kubernetes_secret_v1.cicada_registry.metadata[0].name
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name  = "design-check"
          image = "registry.gitlab.home.shdr.ch/so/cicada@sha256:e8f978a6818ee4037081aad83a4f0e053196de7c733f38d7aa30981478e0708f"
          args = [
            "design-check",
            "--candidate",
            jsonencode({
              previewUrl = "https://4iq5nrxy--metatron-ui.pop.home.shdr.ch/?state=accepted"
              headSha    = "4319b46dae2cc2ed66d5c2775eeef5073e0c82f9"
              routes     = ["/?state=accepted"]
            }),
          ]

          env {
            name  = "CICADA_DESIGN_DESKPLANE_IMAGE"
            value = each.value
          }

          dynamic "env" {
            for_each = toset([
              "CICADA_DAIMYO_CLIENT_ID",
              "CICADA_DAIMYO_CLIENT_SECRET",
              "CICADA_DAIMYO_TOKEN_URL",
              "CICADA_DAIMYO_URL",
              "CICADA_DESIGN_DESKPLANE_URL",
              "CICADA_POP_DOMAIN",
            ])
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = kubernetes_secret_v1.cicada_secrets.metadata[0].name
                  key  = env.value
                }
              }
            }
          }

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }

          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          volume_mount {
            name       = "design-tmp"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "step-ca"
            mount_path = "/var/run/cicada/nats/ca"
            read_only  = true
          }
        }

        volume {
          name = "design-tmp"
          empty_dir {
            size_limit = "256Mi"
          }
        }
        volume {
          name = "step-ca"
          config_map {
            name = kubernetes_config_map_v1.cicada_step_ca_root.metadata[0].name
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations, spec]
  }
}

moved {
  from = helm_release.cicada_daimyo
  to   = helm_release.cicada_daimyo["personal"]
}

resource "helm_release" "cicada_daimyo" {
  for_each = toset(local.daimyo_cicada_orgs)
  depends_on = [
    helm_release.daimyo,
    helm_release.cicada,
  ]

  name             = "cicada-daimyo"
  namespace        = "org-${each.key}"
  repository       = "oci://${local.cicada_registry_host}/so/cicada/charts"
  chart            = "cicada-daimyo"
  version          = "0.1.0-g${local.cicada_daimyo_release}"
  create_namespace = false
  wait             = true
  atomic           = true
  timeout          = 300
  max_history      = 5

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.cicada_daimyo_release))
      error_message = "cicada_daimyo_release must be the full commit sha so/cicada CI published OCI charts for."
    }
  }

  values = [yamlencode(merge(
    {
      org            = each.key
      daimyoInstance = local.daimyo_instance
      project        = "cicada"
      bundleName     = "cicada-molecule-skills"
      approvers      = ["user:shdrch"]
      git = {
        repos = each.key == "seven30" ? ["seven30/*"] : ["so/*"]
      }
      harness = {
        kind = "molecule"
        # modelBudgetUsd omitted (defaults to null in cicada-daimyo >= 57b6ee74 / f62cdad7,
        # supported by daimyo >= 06f15f64): rely on per-role/per-op maxTurns instead of
        # inaccurate LiteLLM dollar caps.
      }
      cicada = {
        baseUrl = "http://cicada.${local.cicada_ns}.svc.cluster.local:${local.cicada_port}"
      }
      agyBuilder = {
        resources = {
          cpu = "2"
        }
      }
      sandboxes = {
        builder = {
          image = "${local.cicada_registry_host}/so/cicada/design@sha256:7a98eed0c4235a4ec4a15914e35e55a9cc5e6a9fcde0396a8cc97abb1d41cfbd"
        }
        design = {
          image = "${local.cicada_registry_host}/so/cicada/design@sha256:7a98eed0c4235a4ec4a15914e35e55a9cc5e6a9fcde0396a8cc97abb1d41cfbd"
        }
      }
      cedarPolicies = {
        enabled = true
      }
    },
    each.key == "seven30" ? {
      # Standalone Seven30 Meridian (seven30/infra): trusts orgs/seven30 tokens
      # and serves seven30-skills, so-skills, aitmpl, and Pop (seven30-tasks
      # egress allows meridian.mars.seven30.xyz, not personal meridian.meridian.svc).
      meridian = {
        url = "https://meridian.mars.seven30.xyz/mcp"
      }
    } : {},
  ))]
}

# RETIRED: replaced by per-org Daimyo ES256 taskTokens (`aud: cicada-effects`,
# `purpose: call`) with cryptographic workload narrowing in cicada-server.
# Retained temporarily for patch-mode apply compatibility; remove via `yuba reconcile`.
resource "random_password" "cicada_wave" {
  for_each = toset(["investigation-reporter", "mitigation"])
  length   = 48
  special  = false
}

resource "vault_kv_secret_v2" "daimyo_cicada_wave" {
  for_each  = random_password.cicada_wave
  mount     = "kv"
  name      = "orgs/personal/cicada-${each.key}"
  data_json = jsonencode({ token = each.value.result })
}
