# =============================================================================
# Cicada — software factory server (sibling repo so/cicada)
# =============================================================================
# One distroless image (registry.gitlab.home.shdr.ch/so/cicada, built by CI on
# main): `/cicada serve` is the REST API, the web UI, the agents' MCP, the
# GitLab webhook and the reconciler. aether owns every cluster object. Keel
# stays off; roll out a verified digest through cicada_image.
#
# The ledger is a `cicada` database on daimyo's CNPG cluster (daimyo-pg), the
# same shape as moira-db on litellm-cnpg. Secrets are files under
# /etc/cicada/secrets (config.rs reads files, never inline secrets).

locals {
  # so/cicada main 64feab3 (pipeline 17637): a writer refused for quota on a
  # model its role no longer runs gets a fresh session, and a planner turn
  # broken by infrastructure is retried after the backoff (122). No
  # migration. Before it 8569c70 (pipeline 16762): the console's item page offers
  # Drop on a waiting item, which the ledger allows since 8087db9. No
  # migration. Before it 8087db9 (pipeline 16737; its ui job failed only on the
  # smoke's copy of the status edges, fixed in 585c17c): a role falls back to
  # its `fallback` model while its own is refused for quota (121), and an
  # operator may drop a waiting item. No migration. Before it b8099b0
  # (pipeline 16256): no challenge rulings, operators
  # can close a finished goal (119), a planner whose repository instructions
  # changed is replaced between turns (120), plus console work. No migration.
  # Before it c4287ea (pipeline 16151): a sandbox falls back to the
  # default branch's `latest` CI image (116); a failed sandbox call does not
  # hold the item and a pushed branch gets its merge request at once (117).
  # No migration. Before it d709f34 (pipeline 16118): infrastructure retries
  # wait 5
  # minutes, then 10, never an hour (115). Before it 70e4961 (pipeline
  # 16102): a lost or starting ci_exec
  # sandbox no longer holds an item (114; the recovery probe's sandbox was
  # parked and filed as the next loss, so BuyerFact item 748 never got a
  # writer), item history is read in bounded pages (113), and console work
  # from the sketch. No migration. Before it 791a613 (pipeline 16023): a
  # repository is paused with
  # `[repo] paused = true` in its workflow file (112): no planner turn,
  # claim, writer turn, case recovery, review or landing, and its items give
  # back their sandbox (1e41063 still ran recovery probes for paused
  # items). No migration. Before it e06e04d (pipeline 15963): an agent a
  # pass replaced gets no session or task until the next pass (111), so a
  # spec change can no longer pin a fresh session to the old revision; also
  # items 718, 314, 704, 720 and 315 (109, 110: review evidence in `show`,
  # bounded notes reads). No migration. Before it 3f3ae45: a lens wait never
  # holds a landing; d6478bc: review is advice given once per item and never
  # a gate (108). Earlier: 14d3d11 (107; forward-only migration 0004, so an
  # older image than that is not a rollback target: recover with a planned
  # restore of the pre-cutover dump), 6acbf1f (104), d73cfbd (100-103),
  # 48392d0 and fa6c7f1 (94-99), f434af1 (93), f7eeb65 (74), a70b47c (73),
  # 9ab5ae6 (72), back to 2ee3cee (60).
  # 68af68e (main pipeline 18055, every job green): a repository Cicada loads
  # gets its daimyo project, its webhook and "pipelines must succeed", and a
  # refusal is one operator Question (decision 123). No migration.
  # e6dd68e (main pipeline 18076): a refused onboarding step asks to add the
  # `cicada` and `cicada-writer` users to the repository's group (124).
  # 5176339 (main pipeline 19235): a repository's work runs in its owner's
  # daimyo org, and people see the orgs daimyo admits them to (decision
  # 125). Needs the [daimyo] default_org/group_orgs config below and
  # daimyo d57b88f4 (GET /v1/me/orgs). No migration.
  # f365b3b (main pipeline green): a session or task daimyo answers 404 for
  # (the removed cicada org's) reads as ended, so its writer or planner is
  # replaced in the repository's org. No migration.
  # b01db86 (main pipeline green): [agents] git_author becomes every synced
  # agent's daimyo git.author (decision 126). Needs daimyo b12d7cb (Agent
  # spec.git). No migration.
  # 99169c8 (main pipeline 19286, every job green): React console + Daimyo org
  # indicator (/v1/me), aligned headers, @pierre/diffs syntax-highlighted
  # Workspace file viewer, SSE reconnect/scroll-reset fix, Insights linear
  # series replay + narrow metrics projection + additive covering indexes
  # (migration 0005_insights_indexes.sql), and immediate retirement of gone
  # (404) writer sessions without infinite infra backoff.
  # c43b6af (main pipeline 19369, every job green): prevent right-rail
  # horizontal overflow on goal and item detail pages (min-w-0, overflow-x-hidden,
  # ClampedText [overflow-wrap:anywhere]) plus UI smoke overflow assertion. No
  # migration.
  # c864353 (main pipeline 19400, every job green): ordered fallback chains
  # (string or list), (org, model)-scoped fallback windows, immediate 403 skip
  # (+ operator escalation when no allowed fallback remains), and [orgs.<org>]
  # server defaults merged beneath repository workflows with downstream
  # fallback inheritance. No migration.
  # 93e49e0 (main pipeline 19536, every job green): fix React O(N^2) /board
  # preload storm + share board cache/debounce SSE, additive partial covering
  # indexes (migration 0006_board_and_roster_indexes.sql) + narrow Index-Only
  # Scan /board projection + O(1) /activity membership check, pooled Daimyo
  # HTTP stream/workspace clients, EVENTS_IDLE 150ms, single-flight +
  # terminal-immutable CachedAgents roster reads (24-way), single-flight
  # OperatorAuth /v1/me/orgs coalescing, parallel show_goal (?items=false),
  # and optional [daimyo] internal_url for in-cluster HTTP.
  # c47785a (main pipeline 19548, every job green): include item_counts
  # ({ total, landed }) in GET /v1/goals via one Index-Only Scan over
  # items_goal_status, add lightweight org-scoped GET /v1/items/index
  # (?scope=active|all), and remove all eager /v1/goals/{id}/board preloading
  # on React console boot (0 /board calls on boot). No migration.
  # 75f87f4 (main pipeline 19579, every job green): eliminate activity
  # "catching up" via server-side recent tool calls — enrich running rows in
  # GET /v1/agents with latest_call directly, add pre-reduced
  # GET /v1/agents/{kind}/{id}/activity/recent backed by Daimyo's indexed
  # /events/recent tail endpoints, and remove client-side forward-replay
  # polling (activity.ts). Requires Daimyo 1e13c3de+. No migration.
  # 9a42011 (main pipeline 19651, every job green): materialize Daimyo
  # session/task observations and running-task latest_call into Postgres
  # (additive migration 0007_agent_observations.sql) via leader-side
  # AgentObserver using Daimyo's REST GET /v1/{sessions,tasks}?org=...&id=...
  # collection filters; settles terminal/404 rows permanently so dead pointers
  # stop polling Daimyo and serves GET /v1/agents purely from Postgres (zero
  # Daimyo calls on the request path). Requires Daimyo 0e4d2513+.
  # 9ce10589 (main pipeline 19965, every job green): Cicada v2 — upstream 403
  # refusal detection, per-org/per-role auto-versioned ConfigBundle skills
  # (GET /v1/orgs/{org}/bundles/{bundle} + wildcard "*"), dev-box burstable
  # writers (500m/1Gi req, 4/8Gi/20Gi lim) + Deskplane browser/tunnel grants +
  # Nix local dev-loop contract, default max_writers = 1 + capability-slice
  # upfront planning + exception-only bounded replan (max_replans = 3,
  # PATCH /v1/goals/{id}, POST /v1/goals/{id}/replan), [repo].locked_paths
  # review warning guardrail, built-in browser-qa lens, additive migration
  # 0008_agent_observation_cost.sql (Daimyo TaskView costUsd), active-only
  # goal progress counts (dropped/split excluded), WatchLiveBadge,
  # VisualProofPanel, and CostBadge. Requires Daimyo 68139604+.
  # fa8a6622 (main pipeline 20022, every job green): per-org [orgs.<org>.meridian]
  # MCP skills grant (wired strictly to seven30 -> https://meridian.mars.seven30.xyz/mcp)
  # plus goal acceptance fallback to the repository's `:latest` CI image tag when
  # `<main_head>` is not published (matching ci_exec decision 116). No migration.
  # 89486473 (main pipeline 20074, every job green): emit Daimyo native
  # spec.harness.fallbackModels on writer/planner/lens agents, move generic
  # vertical capability slicing rules into PLANNER_RULES (dropping hardcoded
  # 4-8 / LOC quotas, embedding cross-feature journeys, tightening blocked_by),
  # and hide dropped items by default in GoalGraphPage with a Show dropped toggle.
  # Requires Daimyo 3100a001+ (rolled out in a6ebb8eb). No migration.
  # 7dfc450a (main pipeline 20155, every job green): Cicada-owned visual proof
  # storage (additive migration 0009_item_proofs.sql), agent upload route
  # POST /v1/agent/proof/{*caption} + attach_proof MCP tool for writers and
  # active browser-qa lenses, Daimyo mcp.files rules (cicada-proof +
  # deskplane-files internal HTTP grants), operator GET /v1/items/{id}/proof/*,
  # and VisualProofPanel authenticated gallery + empty-body fix.
  # ae5fc4b (main pipeline 20726, every job green): empty upfront planner turn
  # recovery (decision 127) — automatically nudges an active goal's planner
  # session when a turn ends with 0 items and 0 open operator questions, bounded
  # by max_replans and escalating cleanly to an operator Question at the cap;
  # waits quietly if an operator Question is open and never mixes the nudge into
  # turns carrying other facts. No migration.
  # b41cb3d (main pipeline 20796, every job green): decision 128 — retire
  # writer/planner sessions whose saved workspace fails to restore cleanly
  # (e.g. escaping symlinks) up to 2 resets before escalating to planner;
  # harden proof.ts to ignore prompt/spec events and *-design.pop.home.shdr.ch
  # Ivy mockups; forbid writers/planners from fabricating missing design/spec
  # kits. Also includes 7909640 + b33cbb8 (locked_paths auto-land gate and
  # repo-qualified safe_paths). No migration.
  # dcfd542 (main pipeline 20817, every job green): decision 129 — support
  # opt-in drop_unfinished on POST /v1/goals/{id}/close (atomically dropping
  # unfinished items and withdrawing open questions via Close Goal dialog
  # confirmation) and close finished goals' planner sessions in Daimyo. No
  # migration.
  # a97837d (main pipeline 20868, every job green): make .cicada/workflow.toml
  # optional when [orgs.<org>] server defaults supply a valid workflow, checking
  # repository visibility + real default_branch via GET /api/v4/projects/:id so
  # only truly unreachable repos raise an onboarding Question. No migration.
  # 8b6c893 + f2fe2bc (main pipelines 20892 / 20903, every job green): instruct
  # agents with local ConfigBundle skills and/or Meridian grants to load
  # relevant pre-loaded skills and Meridian framework/engineering skills before
  # planning, writing, or reviewing (harness-agnostic wording, compatible with
  # omp, claude-code, and molecule); paired with role-scoped `[orgs.seven30.skills]`
  # below. No migration.
  # 3230741 (main pipeline 21004, every job green): Decisions 130–132 — enforce
  # semi-linear merge history (`rebase_merge`) + verify tested base SHA before
  # merge; require a moved head after `review: "changes"` (with matching writer
  # prompt guidance); bound identical writer/planner infra retry loops, handle
  # bloated `/readyz` restore timeouts, attribute mid-turn sidecar fallback
  # 429s cleanly, and surface missing `[ci].sandbox_class` / CI image acceptance
  # holds as auto-withdrawing operator Questions. No migration.
  # 4dc0a87 (main pipeline 21024, every job green): Decision 133 — ignore
  # orphaned `created` (>=120s) and `skipped`/`manual` GitLab pipelines that
  # shadow an effective run on the same SHA, suppress stale `has_conflicts`
  # while GitLab is recalculating mergeability, and immediately send
  # `RebaseConflict` on `open_conflicted` MRs (with liveness no longer hidden
  # behind CI once conflicted). No migration.
  cicada_image = "registry.gitlab.home.shdr.ch/so/cicada@sha256:e58ebd2ed7eb7740963f8fd10b8fd8356738f8f7b7d143b3abb658b48ba1e099"

  cicada_ns            = local.namespaces["cicada"]
  cicada_host          = "cicada.home.shdr.ch"
  cicada_port          = 8080
  cicada_db_host       = "daimyo-pg-rw.daimyo-system.svc.cluster.local"
  cicada_registry_host = "registry.gitlab.home.shdr.ch"

  cicada_labels = {
    "app.kubernetes.io/name"       = "cicada"
    "app.kubernetes.io/part-of"    = "cicada"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
  # The whole toml, including the database URL (a literal connection string;
  # config.rs does not read it from a file or expand variables). It therefore
  # lives in the Secret, not a ConfigMap. Every *_file path is read by Cicada.
  cicada_config = <<-TOML
    database_url = "postgres://cicada:${random_password.cicada_db_password.result}@${local.cicada_db_host}:5432/cicada?sslmode=disable"
    listen = "0.0.0.0:${local.cicada_port}"

    [daimyo]
    url = "https://daimyo.home.shdr.ch"
    # In-cluster HTTP for Cicada's outbound calls to daimyo, avoiding external
    # hairpin TLS/Caddy/Gateway hops while keeping `url` as the JWT issuer.
    internal_url = "http://daimyo-api.daimyo-system.svc.cluster.local"
    # Orgs are owners (Cicada decision 125): a repository runs in its
    # top-level group's org, else the operator's. daimyo.tf
    # daimyo_cicada_orgs must list every org named here.
    default_org = "personal"
    token_url = "https://auth.shdr.ch/realms/aether/protocol/openid-connect/token"
    client_id = "cicada"
    client_secret_file = "/etc/cicada/secrets/daimyo-client-secret"

    [daimyo.group_orgs]
    seven30 = "seven30"

    [gitlab]
    url = "https://gitlab.home.shdr.ch/"
    token_file = "/etc/cicada/secrets/gitlab-token"
    webhook_token_file = "/etc/cicada/secrets/gitlab-webhook-token"
    # Onboarding adds or updates each repository's project hook to this URL
    # (Cicada decision 123).
    webhook_url = "https://${local.cicada_host}/hooks/gitlab"

    [agents]
    # As pods in the Cicada orgs' task namespaces reach this Service.
    mcp_url = "http://cicada.cicada.svc.cluster.local:8080/mcp"
    # Writers load these from daimyo.tf's cicada-skills ConfigBundle (Cicada
    # decision 70): Cloudflare's security-audit skill, for the milestone audits
    # the planner creates.
    skills = { bundle = "cicada-skills", version = 1, names = ["security-audit"] }
    # Every agent Cicada syncs gets this daimyo Agent git.author (decision
    # 126): per-agent GitLab users push, commits read as Cicada.
    git_author = { name = "Cicada", email = "cicada@noreply.shdr.ch" }

    [review]
    # Every repository's default review lens. A repo's own [[lenses]] entry
    # with the same name replaces it; new names add to it.
    # One reviewer, on strong (2026-11-21): with five lenses that all had to
    # pass, a landed item took ~22 lens runs, review held 45% of item time,
    # and the frontier integration lens took 82% of frontier calls
    # (so/cicada docs/research/2026-11-21-verification-over-review.md).
    # On balanced, diff kept failing review (Grok answering in prose instead
    # of the verdict schema, DeepSeek running out the 1 h deadline), so
    # balanced is only the fallback while strong is switched off for quota
    # (decision 121): on 2026-11-26 strong ran out for ~5 h and every item
    # reaching review waited the whole window (crucible item 1173).
    lenses = [
      { name = "diff", model = "moira/strong", fallback = "moira/balanced" },
    ]

    [gardener]
    # Off (2026-11-21): half of the landings since 2026-11-01 were gardening
    # or Cicada's own UI, not product work. A repo's own [gardener]
    # every_landed turns it back on for that repo.
    every_landed = 0

    # Per-org workflow defaults merged beneath each repository's
    # `.cicada/workflow.toml`. Repos may omit role models/fallbacks to track
    # their org's tier policy; repos that override `model` without setting
    # `fallback` inherit the downstream slice of their org's chain.
    [orgs.personal.roles.planner]
    harness = "omp"
    model = "moira/frontier"
    fallback = ["moira/strong", "moira/balanced"]
    effort = "high"
    max_replans = 3

    [orgs.personal.roles.writer]
    harness = "omp"
    model = "moira/strong"
    fallback = ["moira/balanced"]

    [orgs.personal.skills]
    bundle = "cicada-skills"
    version = 1
    writer = ["security-audit"]

    [orgs.personal.browser]
    mcp_url = "http://deskplane-mcp.deskplane.svc:8100/mcp"
    tunnel_url = "wss://${local.deskplane_host}/api/tunnel"
    tools = [
      "tools_profiles",
      "open_browser_sandbox",
      "browser_cdp_url",
      "close_session",
      "browser_navigate",
      "browser_snapshot",
      "browser_screenshot",
      "browser_artifacts",
      "browser_click",
      "browser_hover",
      "browser_fill",
      "browser_type",
      "browser_press",
      "browser_select",
      "browser_check",
      "browser_scroll",
      "browser_wait",
      "browser_tabs",
      "browser_get",
      "browser_is",
      "browser_dialog",
      "browser_emulate",
      "browser_console",
      "browser_network_requests",
      "browser_network_body",
      "browser_axe",
      "browser_vitals",
      "browser_eval",
      "watch_link",
    ]

    [orgs.seven30.roles.planner]
    harness = "omp"
    model = "moira/frontier"
    fallback = ["moira/strong", "moira/balanced"]
    effort = "high"
    max_replans = 3

    [orgs.seven30.roles.writer]
    harness = "omp"
    model = "moira/strong"
    fallback = ["moira/balanced", "moira/flash"]

    [orgs.seven30.skills]
    bundle = "seven30-skills"
    writer = [
      "s30-product-architecture",
      "s30-product-edge",
      "s30-product-identity",
      "s30-product-consumers",
      "s30-product-shipping",
      "s30-local-fakes",
      "s30-e2e-testing",
      "s30-browser-qa",
      "s30-nix-shell",
    ]
    planner = [
      "s30-building-products",
      "s30-product-architecture",
      "s30-product-edge",
      "s30-product-identity",
      "s30-capability-slicing",
      "s30-product-shipping",
      "s30-local-fakes",
      "s30-e2e-testing",
      "s30-browser-qa",
    ]
    lens = [
      "s30-product-architecture",
      "s30-product-edge",
      "s30-product-identity",
      "s30-browser-qa",
      "s30-e2e-testing",
      "s30-local-fakes",
    ]

    [orgs.seven30.browser]
    mcp_url = "http://deskplane-mcp.deskplane.svc:8100/mcp"
    tunnel_url = "wss://${local.deskplane_host}/api/tunnel"
    tools = [
      "tools_profiles",
      "open_browser_sandbox",
      "browser_cdp_url",
      "close_session",
      "browser_navigate",
      "browser_snapshot",
      "browser_screenshot",
      "browser_artifacts",
      "browser_click",
      "browser_hover",
      "browser_fill",
      "browser_type",
      "browser_press",
      "browser_select",
      "browser_check",
      "browser_scroll",
      "browser_wait",
      "browser_tabs",
      "browser_get",
      "browser_is",
      "browser_dialog",
      "browser_emulate",
      "browser_console",
      "browser_network_requests",
      "browser_network_body",
      "browser_axe",
      "browser_vitals",
      "browser_eval",
      "watch_link",
    ]

    [orgs.seven30.meridian]
    mcp_url = "https://meridian.mars.seven30.xyz/mcp"
    audience = "meridian"
    tools = ["meridian_find_skills", "meridian_get_skill"]

    [orgs.seven30.review]
    lenses = [
      { name = "diff", model = "moira/frontier", fallback = ["moira/strong", "moira/balanced"] },
    ]

    [otel]
    endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/traces"

    [auth]
    issuer = "https://auth.shdr.ch/realms/aether"
    audience = "cicada"
    # A person sees the daimyo orgs their cicada-operator token is admitted
    # to (daimyo GET /v1/me/orgs; daimyo.tf Org issuers): the operator both,
    # Seven30 developers seven30. The automation client is admitted to the
    # same orgs as the operator's machine principal.
    ui_client_id = "cicada-operator"
  TOML
}

# Operator-written runtime credentials in OpenBao, read at plan time.
# The kubernetes module cannot reference keycloak_openid_client.cicada (that
# resource lives in tofu/home, and threading a new module variable means
# editing main.tf and talos_cluster.tf, both of which have unrelated
# uncommitted changes). Before the first plan:
#   bao kv put kv/cicada/gitlab \
#     token="$(cat ~/.config/cicada/cicada-user-lander-token)" \
#     client_secret="$(tofu -chdir=tofu/home output -raw keycloak_cicada_client_secret)" \
#     webhook_token="$(cat ~/.config/cicada/gitlab-webhook-token)"
# `token` is the personal access token `cicada-lander` of GitLab user `cicada`
# (api scope; Maintainer of groups `so` and `seven30`; expires 2027-11-25).
# The writers' git token is kv/orgs/cicada/gitlab `token`: personal access
# token `cicada-writer` of user `cicada-writer` (read/write_repository;
# Developer of both groups); daimyo mints the writers' git grants from it.
# Group access tokens cannot join another group, so Cicada uses users
# (Cicada decision 124); a new group needs both users added once.
# `webhook_token` is the secret of every Cicada repository's project hook
# (https://cicada.home.shdr.ch/hooks/gitlab; merge request, pipeline, push
# and note events), which Cicada adds itself when it first loads a
# repository (decision 123); GitLab sends it as X-Gitlab-Token.
data "vault_kv_secret_v2" "cicada_gitlab" {
  mount = "kv"
  name  = "cicada/gitlab"
}

resource "random_password" "cicada_db_password" {
  length  = 32
  special = false
}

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

# basic-auth: CNPG managed.roles reads username/password (moira-db).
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

# cicada.toml plus the three files it names. One Secret so a config change
# and a token change roll the pod together (env-sha below).
resource "kubernetes_secret_v1" "cicada_secrets" {

  metadata {
    name      = "cicada-secrets"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  type = "Opaque"

  data = {
    "cicada.toml"          = local.cicada_config
    "daimyo-client-secret" = data.vault_kv_secret_v2.cicada_gitlab.data["client_secret"]
    "gitlab-token"         = data.vault_kv_secret_v2.cicada_gitlab.data["token"]
    "gitlab-webhook-token" = data.vault_kv_secret_v2.cicada_gitlab.data["webhook_token"]
  }
}

# The chart owns daimyo-pg's `managed.roles` and Helm replaces that list, so
# adding the cicada login there would drop daimyo_api and daimyo_engine; and
# the cluster has no superuser Secret (superuser access is off). The role was
# created once on the primary over the local socket, with the password from
# Secret daimyo-system/cicada-db-credentials (rerun after rotating it):
#   P=$(kubectl get pods -n daimyo-system -l cnpg.io/cluster=daimyo-pg,cnpg.io/instanceRole=primary -o name)
#   PW=$(kubectl get secret -n daimyo-system cicada-db-credentials -o jsonpath='{.data.password}' | base64 -d)
#   kubectl exec -i -n daimyo-system "$P" -c postgres -- psql -U postgres -v ON_ERROR_STOP=1 -v pw="$PW" <<'SQL'
#   SELECT format('CREATE ROLE cicada LOGIN PASSWORD %L', :'pw') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cicada') \gexec
#   SELECT format('ALTER ROLE cicada LOGIN PASSWORD %L', :'pw') \gexec
#   SQL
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

resource "kubernetes_deployment_v1" "cicada" {
  depends_on = [
    kubernetes_secret_v1.cicada_secrets,
    kubernetes_secret_v1.cicada_registry,
    kubectl_manifest.cicada_db,
  ]

  wait_for_rollout = false

  metadata {
    name      = "cicada"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
    annotations = {
      # One replica, and a digest pin: a webhook lands on this process
      # (decision 42) and an unreviewed image must not roll it.
      "roller.aether.sh/enabled" = "false"
    }
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.cicada_labels
    }

    template {
      metadata {
        labels = local.cicada_labels
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(local.cicada_config)
          "aether.shdr.ch/env-sha"    = nonsensitive(sha256(jsonencode(kubernetes_secret_v1.cicada_secrets.data)))
        }
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        security_context {
          # distroless nonroot (Dockerfile).
          run_as_non_root = true
          run_as_user     = 65532
          run_as_group    = 65532
          seccomp_profile { type = "RuntimeDefault" }
        }

        image_pull_secrets {
          name = kubernetes_secret_v1.cicada_registry.metadata[0].name
        }

        container {
          name              = "cicada"
          image             = local.cicada_image
          image_pull_policy = "IfNotPresent"
          args              = ["serve", "--config", "/etc/cicada/config/cicada.toml"]

          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            capabilities { drop = ["ALL"] }
          }

          port {
            name           = "http"
            container_port = local.cicada_port
          }

          # /v1/status requires the operator token. /ui/config.json is the
          # public sign-in document and answers 200 once the process listens.
          readiness_probe {
            http_get {
              path = "/ui/config.json"
              port = "http"
            }
            initial_delay_seconds = 3
            period_seconds        = 10
            timeout_seconds       = 5
          }

          liveness_probe {
            tcp_socket {
              port = "http"
            }
            initial_delay_seconds = 15
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 6
          }

          resources {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { cpu = "1", memory = "512Mi" }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/cicada/config"
            read_only  = true
          }


          volume_mount {
            name       = "secrets"
            mount_path = "/etc/cicada/secrets"
            read_only  = true
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.cicada_secrets.metadata[0].name
            items {
              key  = "cicada.toml"
              path = "cicada.toml"
            }
          }
        }

        volume {
          name = "secrets"
          secret {
            secret_name  = kubernetes_secret_v1.cicada_secrets.metadata[0].name
            default_mode = "0444"
            items {
              key  = "daimyo-client-secret"
              path = "daimyo-client-secret"
            }
            items {
              key  = "gitlab-token"
              path = "gitlab-token"
            }
            items {
              key  = "gitlab-webhook-token"
              path = "gitlab-webhook-token"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}

resource "kubernetes_service_v1" "cicada" {

  metadata {
    name      = "cicada"
    namespace = local.cicada_ns
    labels    = local.cicada_labels
  }

  spec {
    selector = local.cicada_labels

    port {
      name        = "http"
      port        = local.cicada_port
      target_port = "http"
    }
  }
}

# Caddy already sends *.home.shdr.ch at the gateway VIP; this is the
# in-cluster route, same shape as daimyo_route.
resource "kubernetes_manifest" "cicada_route" {
  depends_on = [kubernetes_service_v1.cicada]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "cicada"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      parentRefs = [{
        name        = "main-gateway"
        namespace   = "default"
        sectionName = "http"
      }]
      hostnames = [local.cicada_host]
      rules = [
        # Gate Prometheus /metrics from external/LAN gateway routes without touching
        # authenticated /v1/metrics, /v1/metrics/series, /ui/*, or in-cluster scraping.
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/metrics"
            }
          }]
          filters = [
            {
              type = "RequestHeaderModifier"
              requestHeaderModifier = {
                set = [{ name = "X-Forwarded-Proto", value = "https" }]
              }
            },
            {
              type = "URLRewrite"
              urlRewrite = {
                path = {
                  type            = "ReplaceFullPath"
                  replaceFullPath = "/.well-known/aether-blocked"
                }
              }
            },
          ]
          backendRefs = [{
            name = kubernetes_service_v1.cicada.metadata[0].name
            port = local.cicada_port
          }]
        },
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/"
            }
          }]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [{ name = "X-Forwarded-Proto", value = "https" }]
            }
          }]
          backendRefs = [{
            name = kubernetes_service_v1.cicada.metadata[0].name
            port = local.cicada_port
          }]
        },
      ]
    }
  }
}

# The cicada namespace is not default-deny (only task namespaces and the
# miniflux canary are). These two policies still matter: cicada-tasks is
# default-deny egress, and its allow is daimyo_tasks_egress; this is the
# matching ingress, plus the gateway.
resource "kubernetes_manifest" "cicada_ingress" {
  depends_on = [kubernetes_deployment_v1.cicada]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "cicada-ingress"
      namespace = local.cicada_ns
      labels    = local.cicada_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = { "app.kubernetes.io/name" = "cicada" }
      }
      ingress = [
        {
          # Gateway (Cilium entity) for https://cicada.home.shdr.ch.
          fromEntities = ["ingress"]
          toPorts      = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Writers in the task namespaces of the orgs Cicada works in
          # (daimyo.tf daimyo_cicada_orgs), /mcp.
          fromEndpoints = [for org in local.daimyo_cicada_orgs : {
            matchLabels = { "io.kubernetes.pod.namespace" = "${org}-tasks" }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Cluster collector scrape of /metrics (public; otel_collector.tf).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Daimyo workflow engine (`StepKind::Call` HTTP grants such as Inquest v2
          # dispatching POST /v1/goals with Keycloak cicada-automation client_credentials).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # Metatron control plane dispatching human-approved IaC remediation
          # via POST /v1/goals and probing /ui/config.json health.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.metatron_ns
              "app.kubernetes.io/name"      = "metatron"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
      ]
    }
  }
}
