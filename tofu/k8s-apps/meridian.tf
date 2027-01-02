# =============================================================================
# Meridian: MCP and skills gateway
# =============================================================================
# One address for many MCP servers and skill sources, with per-caller access
# (so/meridian). A consumer connects once and sees the tools and Agent Skills it
# may use. Its whole configuration is the `config` value below: issuers,
# sources, endpoints, access. Changing who may use what is a change to this file.
#
# It took over from LiteLLM's MCP gateway. A server with its own address is a
# direct source here, with the credential LiteLLM used; the third-party
# servers run in the mcp namespace (mcp.tf). Withings keeps accounts of its own:
# Meridian holds one sign-in to it (`login`), kept on meridian-state.
#
# pop gives roles to whoever calls it and Deskplane keeps each caller's
# sessions apart, so each is told the caller by the caller's own issuer.
# Meridian exchanges the token it was given (RFC 8693) for one addressed to
# the server: a person's at Keycloak, as client meridian-exchange
# (keycloak.tf), and an agent's at the Daimyo org's token endpoint
# (daimyo.tf `tokenExchange`). Meridian signs nothing and neither server
# trusts it as an issuer; it reaches Keycloak or Daimyo on each such call,
# with the result kept until the token nears expiry.
#
# The skills in so/orion's chart (deploy/helm/orion/skills) are served from the
# pinned commit, under their own names.
#
# Callers are Daimyo agents and his own computers. An agent's task token, minted
# for audience `meridian` by the org's issuer, names the agent: `daimyo/<agent>`.
# An MCP client on a computer signs in through Keycloak (client meridian-mcp,
# keycloak.tf) and is `keycloak/<username>`. The caller's token stops at
# Meridian; each source gets its own credential.
#
# Release: so/meridian CI publishes the image `main:<sha>` and the chart
# `0.1.0-g<sha>` from each main commit. Set meridian_release to a commit whose
# pipeline has published both.

locals {
  meridian_namespace = local.namespaces["meridian"]
  # cbb95104 (main pipeline 20652): dynamically sync added/updated/removed
  # upstream MCP tools (HTTP & SSE) without restarting Meridian.
  # 46fd4304 (main pipeline 21235): SWR upstream/search refresh, shop skill
  # collision cache fix, 1000-item pagination, no proxied skill fan-out on
  # resources/*, lazy RFC 8693 token exchange, and mcp.method OTel attribute.
  # 8da107f1 (main pipeline 22656): W3C trace context to sources, GenAI/MCP
  # semconv tool spans, the run from the issuer's `run` claim, and
  # meridian_feedback.
  # a3e22e85 (main pipeline 27589): propagate caller-scoped budgeted upstream
  # server instructions on server/discover and initialize alongside 300s
  # private cache TTL and readOnlyHint annotations.
  # 2fe97104 (main pipeline 28629): advertise and handle generic MCP
  # io.modelcontextprotocol/tools-search extension (`tools/search`) reusing
  # BM25F + embeddings + reranker with per-caller authz and zero token exchange.
  # dc1dc42c: `errors` of a source and read budgets per run (`budgets`). An older
  # Meridian refuses a configuration that names either, so take them out before
  # going back.
  # ca041d3f (main pipeline 30131): `redact` of a source hides values in what
  # it answers. An older Meridian refuses a configuration that names `redact`,
  # so remove it before a rollback.
  # 364f7326 (main pipeline 34293): !54 multi-audience RFC 8693 exchange (`exchange = ["cicada", "daimyo"]`).
  # afb09d3f (main pipeline 38102): !60 allow skills matching an MCP source name
  # (drop upstream skill:// resources at mount boundary instead of filtering by
  # source name, restoring `shop` and `baku` skills); also includes !58/!59
  # bounded HTTP refresh recovery and chart latest-tag default since 364f7326.
  meridian_release = "afb09d3f542d087938321581f8c6b21cb504a0fe"
  meridian_labels = {
    "app.kubernetes.io/name"       = "meridian"
    "app.kubernetes.io/managed-by" = "opentofu"
  }
  # Address for his computers, on the internal listener. A Keycloak token's
  # audience is `${local.meridian_public_url}/mcp` (keycloak.tf).
  meridian_host       = "meridian.home.shdr.ch"
  meridian_public_url = "https://${local.meridian_host}"
  # In-cluster address consumers use: `${local.meridian_url}/mcp`.
  meridian_url = "http://meridian.${local.meridian_namespace}.svc.cluster.local:8080"

  # The servers in the mcp namespace (mcp.tf), each with what it is for,
  # which a caller is told when it connects.
  meridian_mcp_servers = {
    annas         = "Find and download books and scholarly articles."
    comfyui       = "Generate and edit images."
    espn          = "Sports scores, schedules, standings and news."
    finviz        = "Stock screening, fundamentals and market news."
    google-maps   = "Places, directions, travel times and weather."
    homeassistant = "The house: lights, climate, devices, automations and their state."
    jellyfin      = "The home media server: films, shows and music to find and play."
    k8s-ro        = "Read-only Kubernetes cluster state: pods, logs, events, workloads, Cilium policies, CNPG clusters and Daimyo CRs (no Secrets, no exec, no writes)."
    karakeep      = "Saved bookmarks and reading lists."
    nextcloud     = "Personal files, notes, calendar, contacts and tasks."
    openalex      = "Scholarly works, authors and citations."
    openfda       = "Drug labels, adverse events and recalls."
    pubmed        = "Biomedical literature."
    ticketmaster  = "Live events, venues and tickets."
    time          = "The current time, and conversion between time zones."
    tmdb          = "Films and shows: details, cast, trending."
    trivy         = "Read-only container image vulnerability scanning against public registries (scan_image, findings_list, findings_get, trivy_version)."
    yourspotify   = "Spotify listening history and statistics."
    yuba-ro       = "Read-only Yuba deployment ledger state for so/aether stacks: last mainline/applied SHA, active leases, WIP owner/age, targeted debt, resource provenance, and recent run records (no tfstate, no writes)."
  }
  # Of such a server's tools, the ones served, where that is not all of them.
  meridian_mcp_only = {
    # Generation, template, workflow and job tools. Not served: install,
    # update and version switching, model downloads, launch/stop/restart and
    # logs (they act on the server, which has no ComfyUI), partner, auth and
    # billing (Comfy credits), and upload_file (it uploads any file the
    # server can read into ComfyUI's input folder).
    comfyui = [
      "server_info",
      "system_stats",
      "free_memory",
      "generate_image",
      "run_template",
      "run_workflow",
      "job",
      "fetch_outputs",
      "search_templates",
      "get_template",
      "fetch_template",
      "list_workflow_slots",
      "list_workflow_notes",
      "set_workflow_slot",
      "vary_workflow",
      "validate_workflow",
      "nodes",
      "search_models",
    ]
    # DataCanvas is off, but the server still lists the openfda_dataframe_*
    # tools, which only answer canvas_disabled.
    openfda = [
      "openfda_drug_profile",
      "openfda_search_adverse_events",
      "openfda_search_animal_events",
      "openfda_search_drug_shortages",
      "openfda_search_tobacco_reports",
      "openfda_search_recalls",
      "openfda_count_values",
      "openfda_describe_fields",
      "openfda_get_drug_label",
      "openfda_search_drug_approvals",
      "openfda_search_device_clearances",
      "openfda_lookup_ndc",
    ]
    # Search and download, for books and for articles.
    annas = [
      "book_search",
      "article_search",
      "book_download",
      "article_download",
    ]
    # Remote container image scanning and findings lookup only. Not served:
    # scan_filesystem (would probe the MCP pod's filesystem) and scan_repository.
    trivy = [
      "scan_image",
      "findings_list",
      "findings_get",
      "trivy_version",
    ]
    # Ledger-only read tools. Omit yuba_check_branch because the pod has no
    # local git clone.
    yuba-ro = [
      "yuba_status",
      "yuba_provenance",
      "yuba_runs",
    ]
    # The read tools. Not served: the account writes (update_user_settings,
    # rename_account, generate_public_share_link, revoke_public_access) and
    # analyze_affinity, which needs a signed-in web session.
    yourspotify = [
      "get_track_stats",
      "get_top_tracks",
      "get_artist_stats",
      "get_top_artists",
      "search_listening_history",
      "create_custom_wrapped",
      "get_listening_timeline",
      "get_artist_rank",
      "get_track_rank",
      "analyze_listening_patterns",
      "get_discovery_insights",
      "compare_listening_periods",
      "export_listening_data",
    ]
  }
  # What such a server's answers must never carry to a caller: `names` are
  # field-name globs, `patterns` regular expressions.
  meridian_mcp_redact = {
    # Service account tokens that vcluster keeps in pod annotations, and any
    # JWT elsewhere, such as in a log line.
    k8s-ro = {
      names    = ["vcluster.loft.sh/token-*"]
      patterns = ["eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"]
    }
  }
  # Not served from qBittorrent: shutdown_app, set_app_preferences (autorun
  # programs, WebUI sign-in, save paths) and install_search_plugin (it runs
  # downloaded Python inside the qBittorrent pod).
  meridian_qbittorrent_tools = [
    "list_torrents",
    "manage_torrents",
    "add_torrent",
    "delete_torrent",
    "get_torrent_files",
    "inspect_torrent",
    "get_categories",
    "wait_for_torrent_status",
    "cleanup_completed",
    "mass_rename",
    "find_duplicates",
    "add_trackers",
    "edit_tracker",
    "remove_trackers",
    "rename_folder",
    "set_file_priority",
    "search_torrents",
    "uninstall_search_plugin",
    "enable_search_plugin",
    "update_search_plugins",
    "get_search_plugins",
    "ban_peers",
    "add_rss_feed",
    "get_rss_feeds",
    "set_rss_rule",
    "get_rss_rules",
    "move_rss_item",
    "get_main_log",
    "get_peer_log",
    "get_system_info",
  ]
  # The read tools LiteLLM's allowlist served from ClickStack, without the
  # `clickstack_` every one of them starts with.
  meridian_clickstack_tools = [
    "list_sources", "describe_source", "list_metrics", "describe_metric",
    "get_alert", "get_dashboard", "get_dashboard_tile", "search_dashboards",
    "query_tile", "query_tiles", "get_saved_search", "timeseries", "table",
    "search", "event_patterns", "event_deltas", "emerging_signals", "sql",
    "trace_waterfall", "trace_top_time_consuming_operations",
  ]
  # so/orion commit whose chart skills are served.
  meridian_orion_skills_commit = "04a6e2cfbbab0c261d6b42422b52c45c2e81568d"
  # so/skills commit whose universal software-engineering skills are served.
  meridian_so_skills_commit = "0327c63caacced0a77dc623769ba6a2acfd50c96"
  # so/acta commit whose Agent Skill (skills/acta-history) is served.
  meridian_acta_skills_commit = "45cb5756e79beb55e00dc3c1dc511eedcfe2cb96"
  # so/augur commit whose Agent Skill (skills/augur-ops) is served.
  meridian_augur_skills_commit = "2e97f324c7258122bf4fd3c6f117384b9d9b80ca"
  # cathrynlavery/diagram-design commit whose editorial diagramming skill is served.
  meridian_diagram_design_commit = "95425ddeaa260935288e498ac36f1a8a7cbd90e6"
  # anomalyco/baku commit matching 0.0.0-dev-155 (so/baku-mcp Dockerfile).
  meridian_baku_skills_commit = "1c545c1b654dee14c2a96836c66e9ca4deacd0f6"

  meridian_sources = merge(
    {
      # A server whose tools all start with its own name is served without
      # the repetition: pharos_list_books, not pharos_pharos_list_books.
      pharos = {
        about   = "The personal library: search and read books, and the skills made from finished ones."
        mcp     = "http://pharos.${local.pharos_namespace}.svc.cluster.local:8080/mcp/"
        headers = { Authorization = "Bearer $PHAROS_MCP_TOKEN" }
        tools   = { "pharos_*" = { name = "*" } }
      }
      acta = {
        about    = "Personal browser, search, and YouTube history archive: hybrid semantic/lexical search, recent activity, schema, stats, and read-only SQL."
        mcp      = "http://acta.${local.acta_ns}.svc.cluster.local/mcp"
        exchange = "acta"
        tools    = { "acta_*" = { name = "*" } }
        only     = ["search", "schema", "sql", "recent", "stats"]
      }
      delphi = {
        about    = "Unified Aether Search, Agent RAG, Associative Graph, Analytical SQL, and Personal Recommendation platform across indexed collections."
        mcp      = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080/mcp"
        exchange = "delphi"
        tools    = { "delphi_*" = { name = "*" } }
        only     = concat(local.meridian_delphi_read_tools, local.meridian_delphi_write_tools)
      }
      osprey = {
        about = "Upstream package intelligence & version-pinned documentation MCP server (OCI, Helm, GitHub, Cargo, npm, PyPI, Go, OpenTofu, Maven, Ansible, OSV advisories, Delphi hybrid docs search)."
        mcp   = "http://osprey.${local.osprey_ns}.svc.cluster.local:${local.osprey_port}/mcp"
        only  = ["resolve_package", "list_versions", "inspect_artifact", "changelog", "package_advisories", "search_docs", "list_files", "read_file"]
      }
      seshi = {
        about = "Coding-agent session history (Claude Code, Codex, Cursor, Antigravity, omp, pi, OpenCode): list, search, and read past coding sessions' transcripts. Read only."
        mcp   = "http://seshi-mcp.${local.seshi_namespace}.svc.cluster.local:${local.seshi_mcp_port}/mcp"
      }
      x-bridge = {
        about   = "The archive of X (Twitter) bookmarks and other collections: search and read tweets."
        mcp     = "http://x-bridge.x-bridge.svc.cluster.local/mcp"
        headers = { Authorization = "Bearer $X_BRIDGE_MCP_TOKEN" }
      }
      fm = {
        about   = "The running Football Manager save: read and change the game."
        mcp     = "http://fm-mcp.games.svc.cluster.local:18766/mcp"
        headers = { Authorization = "Bearer $FM_MCP_TOKEN" }
        tools   = { "fm_*" = { name = "*" } }
      }
      clickstack = {
        about   = "The homelab's logs, traces and metrics. Read only."
        mcp     = "http://hyperdx.hyperdx.svc.cluster.local:3000/api/mcp"
        headers = { Authorization = "Bearer $HYPERDX_MCP_TOKEN" }
        tools   = { "clickstack_*" = { name = "*" } }
        only    = local.meridian_clickstack_tools
        # The 5 GB cap per query (hyperdx_reader_profile) only names its limit.
        errors = {
          "Limit for rows or bytes to read exceeded" = "Stopped at 5 GB; this says nothing about the logs. Name the service, shorten the time, add a whole word with hasToken(lower(Body), 'word'), select fewer columns. Don't slice."
        }
      }
      sourcegull = {
        about   = "Code search across every repository: search, read files, find symbols."
        mcp     = "http://sourcegull-web.sourcegull.svc.cluster.local:7080/.api/mcp"
        headers = { Authorization = "Bearer $SOURCEGULL_MCP_TOKEN" }
      }
      instacart = {
        about = "Grocery shopping: carts, items and orders."
        mcp   = "http://instacart-mcp.instacart-mcp.svc.cluster.local:8080/mcp"
        tools = { "instacart_*" = { name = "*" } }
      }
      metatron = {
        about = "Metatron security control plane: live ClickHouse telemetry pulse, Post-Quantum CBOM & active sweeps, OpenGraph chokepoints & Change Simulator, NDR alerts & 90-day Temporal Rewind, autonomous pentests, Patch Management, Tracker remediations, and operator approvals."
        mcp   = "http://metatron.${local.metatron_ns}.svc.cluster.local:${local.metatron_port}/mcp"
        tools = { "metatron_*" = { name = "*" } }
      }
      siren = {
        about = "The music library and its ratings: albums, artists, similar albums, recommendations."
        mcp   = "http://siren-mcp.siren.svc.cluster.local:8082/mcp"
      }
      shop = {
        about = "Shopping across online stores: find products, carts, checkout."
        mcp   = "https://mcp.shop.com/"
      }
      # One sign-in to Shedrach's Withings account, made once in a browser
      # from the link meridian_login gives.
      withings = {
        about = "Health measurements: sleep, weight, activity, heart."
        mcp   = "https://mcp.withings.com/mcp"
        login = true
      }
      # Deskplane keeps each caller's sessions apart and pop/daimyo enforce
      # per-caller authz, so each is told the caller by the caller's own
      # issuer: Meridian exchanges the token it was given for one addressed
      # to the server (RFC 8693, `exchange` on the issuers above).
      deskplane = {
        about    = "Remote desktops, browsers and phones to see and operate."
        mcp      = "http://deskplane-mcp.deskplane.svc.cluster.local:8100/mcp?tools=all"
        exchange = "deskplane"
        timeout  = "30m"
      }
      pop = {
        about    = "The deploy platform: projects, deploys, aliases and rollbacks."
        mcp      = "https://pop.home.shdr.ch/mcp/aether"
        exchange = "pop"
      }
      # Daimyo personal org control plane (human callers only — excluded from
      # daimyo/orion below and not in Org.spec.tokenExchange).
      daimyo = {
        about    = "Daimyo agent control plane: run agents, sessions, workflows, approvals, and Kata dev sandboxes (org personal)."
        mcp      = "http://${local.daimyo_svc_name}.${local.daimyo_ns}.svc.cluster.local/mcp?org=personal"
        exchange = "daimyo"
        timeout  = "30m"
      }
      # Cicada operator control plane (human callers only — excluded from
      # daimyo/orion below and not in Org.spec.tokenExchange; discovery uses
      # meridian-exchange gated to initialize/ping/tools/list only).
      cicada = {
        about    = "Cicada software factory operator control plane: intents, MRs, CI, deploys, approvals, priority, signals, and deploy holds."
        mcp      = "http://cicada.${local.cicada_ns}.svc.cluster.local:${local.cicada_port}/api/v1/mcp"
        exchange = ["cicada", "daimyo"]
      }
      turmeric = {
        about    = "Product analytics, session replay inspection, frontend error/root-cause debugging, web vitals, heatmaps, AI scanners, alerts and SQL."
        mcp      = "http://turmeric-turmeric-api.${local.turmeric_namespace}.svc.cluster.local:8082/mcp"
        exchange = "turmeric"
        timeout  = "2m"
      }
      augur = {
        about    = "Augur anomaly detection & forecasting: live episodes, fleet health, model lifecycle, evaluation, and operator feedback."
        mcp      = "http://augur.${local.augur_namespace}.svc.cluster.local:8080/mcp"
        exchange = "augur"
      }
      # Hardcover has no MCP server or OpenAPI spec, only GraphQL: served as
      # hardcover_search, _describe, _query and _mutate.
      hardcover = {
        about   = "Books read and to read, on Hardcover."
        graphql = "https://api.hardcover.app/v1/graphql"
        headers = { Authorization = "Bearer $HARDCOVER_API_KEY" }
      }
      # qbittorrent-mcp-rs speaks only SSE, and asks for a bearer token.
      qbittorrent = {
        about   = "Torrents on the home server."
        mcp     = "http://qbittorrent.${local.mcp_namespace}.svc.cluster.local:${local.mcp_port["qbittorrent"]}/sse"
        headers = { Authorization = "Bearer $QBITTORRENT_MCP_TOKEN" }
        only    = local.meridian_qbittorrent_tools
      }
      # grafana/mcp-grafana v2.10.0 in read-only alerting mode (mcp.tf).
      # Reuses Grafana's existing Viewer SA token (grafana_orion_sa_token).
      grafana-ro = {
        about   = "Read-only Grafana alert rules (alerting_rules_read): list, inspect, and compare versions of Grafana-managed alert rules via /api/v1/provisioning/alert-rules and /api/prometheus/grafana/api/v1/rules (no writes, no queries, no datasource proxy)."
        mcp     = "http://grafana-ro.${local.mcp_namespace}.svc.cluster.local:${local.mcp_port["grafana-ro"]}/mcp"
        headers = { Authorization = "Bearer $GRAFANA_RO_MCP_TOKEN" }
        only    = ["alerting_rules_read"]
      }
      # Hardened GPU-enabled Baku (headless Blender / Blood) server (mcp.tf).
      # Kept outside meridian_mcp_servers so it can carry timeout = "30m".
      baku = {
        about   = "Headless GPU-enabled Blender / Blood 3D engine on talos-neo: author scenes in Blood 0.0.28 (ba_run), run Baku commands (ba_call: render, contact sheets, image diff/stats, lint/overlaps/clearance, bake, export GLB), read docs (ba_guide), and inspect runtime status or workspace files (ba_status)."
        mcp     = "http://baku.${local.mcp_namespace}.svc.cluster.local:${local.mcp_port["baku"]}/mcp"
        timeout = "30m"
      }
      orion-skills = {
        skills = "https://gitlab.home.shdr.ch/so/orion.git#${local.meridian_orion_skills_commit}"
      }
      so-skills = {
        skills = "https://gitlab.home.shdr.ch/so/skills.git#${local.meridian_so_skills_commit}"
      }
      acta-skills = {
        skills = "https://gitlab.home.shdr.ch/so/acta.git#${local.meridian_acta_skills_commit}"
        path   = "skills"
      }
      augur-skills = {
        skills = "https://gitlab.home.shdr.ch/so/augur.git#${local.meridian_augur_skills_commit}"
        path   = "skills"
      }
      diagram-skills = {
        skills = "https://github.com/cathrynlavery/diagram-design.git#${local.meridian_diagram_design_commit}"
        path   = "skills"
      }
      # Only the `baku` skill: sibling `.opencode/skills/baku-blood/SKILL.md` is a
      # relative symlink to `../../../bindings/blood/SKILL.md`, outside sparse checkout.
      baku-skills = {
        skills = "https://github.com/anomalyco/baku.git#${local.meridian_baku_skills_commit}"
        path   = ".opencode/skills"
        only   = ["baku"]
      }
    },
    {
      for server, about in local.meridian_mcp_servers : server => merge(
        {
          mcp   = "http://${server}.${local.mcp_namespace}.svc.cluster.local:${local.mcp_port[server]}/mcp"
          about = about
        },
        contains(keys(local.meridian_mcp_only), server) ? { only = local.meridian_mcp_only[server] } : {},
        contains(keys(local.meridian_mcp_redact), server) ? { redact = local.meridian_mcp_redact[server] } : {},
      )
    },
  )

  # Delphi tool tiers: keep non-owner callers strictly read-only.
  # Legacy investigators/verifier/releaser retain their original 6 read tools;
  # Orion agents get all 15 read tools; record_feedback/retract_feedback are
  # reserved for the owner (keycloak/shdrch via ["*"] / explicit Orion actions).
  meridian_delphi_legacy_read_tools = [
    "list_collections",
    "search",
    "get_record",
    "get_context",
    "sql_schema",
    "sql_query",
  ]
  meridian_delphi_read_tools = concat(local.meridian_delphi_legacy_read_tools, [
    "pack_context",
    "match_field",
    "rank_candidates",
    "recommend",
    "collection_coverage",
    "list_changes",
    "graph_neighbors",
    "graph_path",
    "graph_subgraph",
  ])
  meridian_delphi_write_tools = [
    "record_feedback",
    "retract_feedback",
  ]
  meridian_delphi_legacy_read_access = [for tool in local.meridian_delphi_legacy_read_tools : "delphi:${tool}"]
  meridian_delphi_read_access        = [for tool in local.meridian_delphi_read_tools : "delphi:${tool}"]

  # Orion agents get every Meridian source except Daimyo's and Cicada's human control planes,
  # and only the 15 read-only Delphi tools (feedback writes stay owner-only).
  meridian_orion_sources = concat(
    sort([for name in keys(local.meridian_sources) : name if name != "daimyo" && name != "cicada" && name != "delphi"]),
    local.meridian_delphi_read_access,
  )
  # Shared read-only evidence and skills list for both Cicada investigators so they cannot drift apart.
  meridian_investigator_sources = concat(
    ["so-skills", "augur-skills", "diagram-skills", "sourcegull", "clickstack", "turmeric", "k8s-ro", "grafana-ro", "metatron", "augur", "trivy", "osprey", "yuba-ro"],
    local.meridian_delphi_legacy_read_access,
  )

  meridian_config = {
    # Where a person lands after signing a source in, and where the sign-ins
    # are kept (the meridian-state claim).
    url    = local.meridian_public_url
    logins = "/var/lib/meridian/logins.json"
    # Finding a tool by what it is for: LiteLLM's embedding and reranking
    # models, with a key that may use those two and nothing else.
    search = {
      models = "http://litellm.litellm.svc.cluster.local:4000/v1"
      key    = "$MERIDIAN_SEARCH_KEY"
      embed  = "aether/wemm-embedding-omni-9b"
      rerank = "aether/qwen3-vl-reranker-8b"
    }
    issuers = {
      daimyo = {
        url      = "https://daimyo.home.shdr.ch/orgs/personal"
        audience = "meridian"
        caller   = "agent"
        # The org's token endpoint exchanges a task token for one addressed
        # to a source (daimyo.tf `tokenExchange`); the task token itself is
        # the credential, so there is no client.
        exchange = true
        # The claim naming the run (a task or session) a call belongs to, so
        # its calls and feedback group by run in ClickStack.
        run = "run"
      }
      keycloak = {
        url      = "https://auth.shdr.ch/realms/aether"
        audience = "${local.meridian_public_url}/mcp"
        caller   = "preferred_username"
        # The realm roles a person holds, for `roles` below. OpenWebUI's
        # tokens carry them (keycloak.tf openwebui_roles).
        roles = "roles"
        # Keycloak exchanges a person's token for one addressed to a source
        # (`exchange` sources below), with Meridian as client
        # meridian-exchange (keycloak.tf).
        exchange = { client = "meridian-exchange", secret = "$MERIDIAN_EXCHANGE_SECRET" }
      }
      # In-cluster workloads using projected Kubernetes ServiceAccount JWTs
      # (same issuer as Delphi; `sub` is `system:serviceaccount:<ns>:<sa>`).
      k8s = {
        url      = "https://oidc.k8s.home.shdr.ch"
        audience = "meridian"
        caller   = "sub"
      }
    }
    sources = local.meridian_sources
    access = merge({
      "daimyo/orion" = local.meridian_orion_sources
      # Orion server (/api/mcp/home) calls espn & finviz for feed workloads
      # with a keyless projected K8s ServiceAccount JWT.
      "k8s/system:serviceaccount:orion:default" = ["espn", "finviz"]
      # Orion's other main agent, the same assistant on the molecule runner.
      "daimyo/orion-molecule" = local.meridian_orion_sources
      # orion.tf: dev reads the homelab's telemetry, rogue runs on an external
      # model and gets the home qBittorrent and nothing else.
      "daimyo/dev"   = ["clickstack", "turmeric"]
      "daimyo/rogue" = ["qbittorrent"]
      # so/topaz: CI job records and runner placement via clickstack_sql.
      "daimyo/topaz" = ["clickstack"]
      # so/inquest v3: incident triage Molecule swarm specialists.
      "daimyo/inquest-lead"      = ["clickstack", "sourcegull", "osprey"]
      "daimyo/inquest-telemetry" = ["clickstack", "turmeric", "metatron", "k8s-ro"]
      "daimyo/inquest-code"      = ["sourcegull", "osprey"]
      # so/cicada: Molecule Swarm roles — remote so/skills + diagram-design + scoped read-only telemetry/code.
      "daimyo/builder"      = ["so-skills", "sourcegull", "trivy", "osprey", "yuba-ro"]
      "daimyo/builder-agy"  = ["so-skills", "sourcegull", "trivy", "osprey", "yuba-ro"]
      "daimyo/reviewer"     = ["so-skills", "diagram-skills", "sourcegull", "osprey"]
      "daimyo/reviewer-agy" = ["so-skills", "diagram-skills", "sourcegull", "osprey"]
      "daimyo/triage"       = ["so-skills", "augur-skills", "diagram-skills", "clickstack", "turmeric", "augur", "metatron"]
      "daimyo/decision"     = ["so-skills", "sourcegull", "clickstack", "turmeric", "trivy", "osprey", "yuba-ro"]
      # Pop preview tools are named one by one, as the cicada-daimyo chart's
      # groups: designer gets `feedback` and `publish`, lead gets `feedback`.
      "daimyo/designer"         = ["so-skills", "diagram-skills", "sourcegull", "clickstack", "turmeric", "osprey", "pop:deploy_get", "pop:feedback_get", "pop:feedback_list", "pop:projects_list", "pop:project_create", "pop:project_access_get", "pop:deploy_begin", "pop:deploy_files", "pop:deploy_finalize", "pop:deploy_read_file", "pop:feedback_set_status"]
      "daimyo/lead"             = ["so-skills", "diagram-skills", "sourcegull", "clickstack", "turmeric", "k8s-ro", "grafana-ro", "osprey", "yuba-ro", "pop:deploy_get", "pop:feedback_get", "pop:feedback_list"]
      "daimyo/investigator"     = local.meridian_investigator_sources
      "daimyo/investigator-agy" = local.meridian_investigator_sources
      "daimyo/verifier"         = concat(["so-skills", "augur-skills", "sourcegull", "clickstack", "turmeric", "k8s-ro", "grafana-ro", "metatron", "augur", "trivy", "osprey", "yuba-ro"], local.meridian_delphi_legacy_read_access)
      # Checks each release before it merges and once it is live, as verifier did.
      "daimyo/releaser" = concat(["so-skills", "augur-skills", "sourcegull", "clickstack", "turmeric", "k8s-ro", "grafana-ro", "metatron", "augur", "trivy", "osprey", "yuba-ro"], local.meridian_delphi_legacy_read_access)
      # so/metatron: autonomous pentest swarm private-repo whitebox auditing.
      "daimyo/metatron-recon"    = ["sourcegull"]
      "daimyo/metatron-appsec"   = ["sourcegull", "deskplane"]
      "daimyo/metatron-verifier" = ["sourcegull", "deskplane"]
      "keycloak/shdrch"          = ["*"]
      }, { for name, sources in {
        "daimyo/turmeric-investigator-explain"   = ["turmeric"]
        "daimyo/turmeric-investigator"           = ["turmeric", "sourcegull", "clickstack"]
        "daimyo/turmeric-investigator-reproduce" = ["turmeric", "sourcegull", "clickstack", "deskplane"]
    } : name => sources if local.turmeric_investigator_enabled })
    # Whoever may sign in to OpenWebUI (OAUTH_ALLOWED_ROLES, openwebui.tf)
    # gets, as themselves, the sources that only read public information:
    # nothing of the home, nothing that is one person's account.
    roles = {
      "keycloak/openwebui-user" = [
        "time", "tmdb", "espn", "finviz", "ticketmaster",
        "openalex", "pubmed", "openfda", "google-maps", "osprey",
      ]
    }
  }
}

# What must outlive the pod: the sign-ins Meridian holds for sources with a
# `login`. Two pods can mount it, so a new one starts before the old one stops.
resource "kubernetes_persistent_volume_claim_v1" "meridian_state" {
  metadata {
    name      = "meridian-state"
    namespace = local.meridian_namespace
  }
  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = local.platform_cfg.storage_class_cephfs
    resources { requests = { storage = "1Gi" } }
  }
}

# The credentials the configuration names as $NAME.
resource "kubernetes_secret_v1" "meridian_env" {

  metadata {
    name      = "meridian-env"
    namespace = local.meridian_namespace
    labels    = local.meridian_labels
  }

  data = {
    PHAROS_MCP_TOKEN         = random_password.pharos_mcp_token.result
    X_BRIDGE_MCP_TOKEN       = random_password.x_bridge_mcp_token.result
    FM_MCP_TOKEN             = random_password.fm_mcp_token.result
    HYPERDX_MCP_TOKEN        = local.secrets["hyperdx.api_key"]
    SOURCEGULL_MCP_TOKEN     = data.vault_kv_secret_v2.sourcegull_mcp.data["token"]
    HARDCOVER_API_KEY        = local.secrets["hardcover.api_key"]
    QBITTORRENT_MCP_TOKEN    = random_password.litellm_qbit_mcp.result
    GRAFANA_RO_MCP_TOKEN     = random_password.grafana_ro_mcp_token_20261227.result
    MERIDIAN_EXCHANGE_SECRET = local.meridian_exchange_client_secret
    MERIDIAN_SEARCH_KEY      = local.secrets["litellm.virtual_keys.meridian"]
  }
}

resource "kubernetes_secret_v1" "meridian_registry" {

  metadata {
    name      = "meridian-gitlab-registry"
    namespace = local.meridian_namespace
    labels    = local.meridian_labels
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

resource "helm_release" "meridian" {
  depends_on = [
    kubernetes_secret_v1.meridian_env,
    kubernetes_secret_v1.meridian_registry,
  ]

  name        = "meridian"
  repository  = "oci://${local.gitlab_registry_host}/so/meridian/charts"
  chart       = "meridian"
  version     = "0.1.0-g${local.meridian_release}"
  namespace   = local.meridian_namespace
  wait        = true
  atomic      = true
  timeout     = 300
  max_history = 5

  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.meridian_release))
      error_message = "meridian_release must be the full commit sha so/meridian CI published an image and a chart for."
    }
  }

  values = [yamlencode({
    image = {
      repository = "${local.gitlab_registry_host}/so/meridian/main"
      tag        = "latest"
      pullPolicy = "Always"
    }
    imagePullSecrets = [{ name = kubernetes_secret_v1.meridian_registry.metadata[0].name }]
    existingSecret   = kubernetes_secret_v1.meridian_env.metadata[0].name
    state            = { claim = kubernetes_persistent_volume_claim_v1.meridian_state.metadata[0].name }
    # A changed `config` is taken up by the running pod. A rotated source
    # credential is not: restart the Deployment after rotating one.
    env = {
      OTEL_EXPORTER_OTLP_ENDPOINT = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318"
      OTEL_SERVICE_NAME           = "meridian"
      OTEL_RESOURCE_ATTRIBUTES    = "service.namespace=meridian,deployment.environment.name=home"
    }
    config = local.meridian_config
  })]
}

# The Meridian chart exposes no Deployment annotation passthrough, so opt into
# aether-k8s-roller via server-side apply (same pattern as deskplane/mnemo).
resource "kubernetes_annotations" "meridian_roller" {
  depends_on = [helm_release.meridian]

  api_version = "apps/v1"
  kind        = "Deployment"

  metadata {
    name      = "meridian"
    namespace = local.meridian_namespace
  }

  annotations = {
    "roller.aether.sh/enabled" = "true"
  }

  field_manager = "roller-optin"
  force         = true
}

# --- Private route -----------------------------------------------------------
# *.home.shdr.ch internal listener; the namespace's exposure=internal gives it
# gateway-access. Meridian refuses every request without a token it can verify.
resource "kubernetes_manifest" "meridian_route" {
  depends_on = [helm_release.meridian]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "meridian"
      namespace = local.meridian_namespace
      labels    = local.meridian_labels
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.meridian_host]
      rules = [
        # Gate Prometheus /metrics from external/LAN gateway routes (in-cluster
        # scraping on meridian.meridian.svc.cluster.local:8080/metrics is unaffected).
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/metrics"
            }
          }]
          filters = [{
            type = "URLRewrite"
            urlRewrite = {
              path = {
                type            = "ReplaceFullPath"
                replaceFullPath = "/.well-known/aether-blocked"
              }
            }
          }]
          backendRefs = [{
            kind = "Service"
            name = "meridian"
            port = 8080
          }]
        },
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/"
            }
          }]
          backendRefs = [{
            kind = "Service"
            name = "meridian"
            port = 8080
          }]
        },
      ]
    }
  }
}
