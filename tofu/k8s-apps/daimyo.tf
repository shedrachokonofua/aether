# =============================================================================
# Daimyo — self-hosted agent control plane (sibling repo ../daimyo)
# =============================================================================
# Daimyo ships the container images (registry.gitlab.home.shdr.ch/so/
# daimyo/*, pinned by digest from CI) plus its Helm chart
# (../daimyo/deploy/helm/daimyo); aether owns every cluster object. The chart
# carries its NATS subchart, CNPG Cluster and RBAC; this file owns the
# namespaces (via namespace_contracts.tf), the registry pull secret, the
# credential Secrets, the Helm release, the Org/Project/Agent bootstrap CRs,
# the task-namespace CiliumNetworkPolicies, and the HTTPRoute.
#
# Requires the daimyo checkout as a sibling of aether
# (../daimyo/deploy/helm/daimyo/Chart.yaml) — fail with an actionable
# message, not file() noise.
#
# Stages (targeted plans, smallest blast radius first):
#   1. namespaces/contracts (namespace_contracts.tf stanzas, this file: none)
#   2. OpenBao/Keycloak (openbao_daimyo.tf, keycloak.tf, keycloak_seven30.tf)
#   3. backing stores (S3 buckets/identities below, CNPG via the chart)
#   4. helm_release.daimyo + HTTPRoute (this file)
#   5. Caddy: `*.home.shdr.ch` wildcard already routes to the Gateway VIP;
#      no Caddy change needed.

locals {
  # Pinned so/daimyo main commit SHA whose CI published
  # oci://registry.gitlab.home.shdr.ch/so/daimyo/charts/daimyo:0.1.0-g<sha>.
  # Pipeline 25807 (6edc0deb): P0/P1a/P1b + V1-V5 verification (shared machine
  # kernel, session/swarm machines, fenced leases, swarm-attached sandboxes,
  # hierarchical/rolling governance, persistent swarms, StateStore/DocStore,
  # migrations 0108-0119, regenerated Agent CRD).
  # Pipeline 26026 (0e1bbb4c): Batch 1 + Batch 2 machine primitives (workflow-owned
  # swarms, atomic POST /v1/swarms bootstrap, standalone role pools, resultSchema,
  # declarative external triggers, requestBoardMany + group_settled, 0-LLM call/callEnded).
  # Pipeline 26521 (adfc9da3): swarm sandboxes (one kata-swarm pod per swarm,
  # slot-<n> containers, daimyo-exec Landlock wrapper, vfs materialization),
  # git proxy on its own `git` port 8082, lease push fence, requestApproval
  # machine action; SandboxClass CRD gains runtimeClassName + swarm; migrations 0129-0133.
  # fd80464f (main pipeline 32632): batch !146 (durable exec/jobs v2, org quota queue,
  # migration 0157) + !147 (advisory-lock probe reuse, PG hotspot indexes 0158-0161) +
  # !148 (SkillRouter outer timeout headroom) + molecule!68-!71 (pin 43818cad).
  # 2e0aa4d0 (main pipeline 32781): intent-order turn ordering (migration 0162),
  # workflow event output release (38e9c59c), ci-cargo.sh /ci/tmp fix (3489a12).
  # 2c7fa925 (pipeline 33527) includes the shared-turn ordering policy and Org CRD.
  # fdd196f0 (main pipeline 33911, chart:publish 129700, sha256:193eaecf...):
  # !183 Knob Audit (#1, #4, #5, #6, #21, #22), lease.rs Rule #3,
  # CODE_RUNNER_DRAINING = -32004, additive migration 0164.
  # e0b27ea5 (main pipeline 34046, chart:publish 130328, sha256:fa87c195...):
  # !187 opt-in allowPushOptions guard on Git grants (+ agents/workflows CRDs).
  # e7a9760c (main pipeline 34186): !188 external/idle inbox livelock fix + migration 0165.
  # cac5635d (main pipeline 34247): !189 EMFILE quarantine, 2m/5m bounded 409 waits, 10m cmd deadline, git low-speed defaults.
  # dd4a96cd (main pipeline 34370): !190 molecule cold-launch gate + !191 scoped-git-writes on Molecule.
  # 0cba7843 (main pipeline 34551): !193 fix unqualified session_id in live_remote_job! (park/begin_release) + settle NotFound remote jobs.
  # b1c7c8ad (main pipeline 34832): !192, !197, !200 (Agent observedGeneration), !196 and later fixes.
  # 70a23bc9 (main pipeline 36034, chart:publish 139460): restricted Git writes on molecule (!219),
  # model gateway grant (!126, not configured here) and the agents/workflows CRD fields for both.
  # daimyo_chart_release and daimyo_crd_release live in daimyo_release.tf.
  # NOTE: the chart's helpers treat a `sha256:`-prefixed tag as a digest
  # (`repo@sha256:…`), so pass the digest as the tag (M1E2EAether's fix).
  # Server, sidecar and harnesses 3f04716 (tag release-1021a, main pipeline
  # 7470): Agent resources.requests may sit below the cpu/memory limits
  # (pods reserve less than they may burst to), and a session pod pre-spawns
  # its harness CLI at pod start so the first turn after `:warm` skips the
  # CLI cold start. CRDs applied server-side first (agents, sandboxclasses).
  # Before that, server da1eb9c (tag release-1015c, pipeline 6958): claim, timer, outbox
  # and schedule loops wake on a PostgreSQL NOTIFY with a 5 s backstop
  # instead of polling every 250 ms (idle 35 -> 4 tx/s per server in dev).
  # Sidecar, and before that the server, 5b3ded4 (tag release-1015b, pipeline 6951): a hot
  # session's attached files are delivered into the running pod (sidecar
  # writes through a whole-volume /live-workspace alias; release-1015a's
  # nested read-write subPath could not start under Kata). Before that the
  # server was 9a7212d (tag release-1014d, pipeline 6935): a rewind of a hot
  # session stops its pod and waits until it is gone before cutting the
  # journal, so the next turn relaunches from the cut workspace. Before that
  # 09e7eb0 (tag release-1014c, pipeline 6925): session and task event
  # streams wake on a PostgreSQL NOTIFY in the appending transaction instead
  # of a 1 s poll (30 s re-read backstop). Sidecar, and before that the
  # server, c694ac8 (tag release-1014b, pipeline 6918): an idle hot
  # session notices its pod vanished and goes cold, a message to a dead pod
  # relaunches it instead of losing the turn, a replica that loses a task
  # lease stops writing it, session rewind and branching (migration 0041),
  # and the chart's image pre-pull DaemonSet. Before that, f784955 (agent
  # pods may carry config.launcher.priorityClass, unset here) and 9030a52
  # (tag reattach-alive, pipeline 6866): a severed agent
  # stream locates the pod every time and reattaches while it is alive
  # (0.5 s backoff doubling to 30 s, reset on progress); only a missing pod,
  # or ~10 minutes of severings without progress, loses or resumes the task.
  # Sidecar 3b8f263 (tag agent-api, pipeline 6859): agents and
  # projects can be created, updated and deleted through the API
  # (API-managed Agent/Project CRs, server-side applied with fieldManager
  # daimyo-api and label daimyo.shdr.ch/managed-by=api; the chart's org Role
  # gained create/patch/update/delete on agents and projects), and codex is
  # no longer a built-in harness (the Agent CRD enum dropped `codex`, applied
  # server-side first; the server refuses a `codex` image key). Before that:
  # consistent journal archives and restore fallback (1eec468, migration
  # 0040), bounded sidecar memory and file routes that wait for a starting
  # pod (97e9437), lost agent streams, model slots, the cold-resume histogram
  # and session file PUT (d172f36). Migrations through 0040.
  # Server 767449e (pipeline on so/daimyo main): sandbox launch runs in its
  # own task, so a dropped create no longer leaves the row `creating` with a
  # running pod that holds quota and refuses deletion. Before that af132ff
  # (pipeline 7609): HTTP GrantAuth task tokens, attested custom harness
  # images and image-bundled skills. Keeps d49dd90's 256Mi sidecar memory
  # limit (request 64Mi).
  # Server 0e818b8: 7f40da5 plus a `ping` comment every 15 s on silent
  # sandbox exec streams (G22; the gateway resets a stream idle for 300 s and
  # cut goal acceptance and ci_exec mid-run). Sidecar stays at 7f40da5.
  # Server and sidecar 7f40da5 (main pipeline 8086): group git grants
  # (`so/*`), per-agent GitLab identities with a per-task PAT, and the
  # kubernetes grant (a read-only `dev` ServiceAccount, label-gated
  # kube-apiserver egress). Migration 0046 adds git_identities and
  # git_memberships (additive; the pre-upgrade hook applies it). CRDs orgs
  # and agents applied server-side first. Harnesses unchanged. Before that,
  # server and sidecar 9d1cfe8 (main pipeline 8069): explicit workload
  # identity. A session pod's token sub is `session:<org>/<project>/<agent>/
  # <id>` (tasks keep `task:`), grants.json carries `workload {kind,id}`,
  # session tool approvals use /v1/sessions/{id}/tool-*, session sandboxes are
  # owned as `session` and deleted on close. Migration 0045 renames
  # grants_issued/deskplane_cleanup task_id to workload_id + workload_kind:
  # a contract migration, so it ships as a downtime upgrade (server scaled to
  # 0 for the hook) and hot session pods are cycled after it. Orion a51e5b1
  # and Cicada 2ee3cee accept `session:` subs. Before that, server 2f64e17: an
  # exec may run up to the sandbox's remaining TTL, not the
  # 600 s default (G21; goal acceptance was cut at ten minutes). Before that
  # 877174b (main pipeline 7958): task claims and adoption skip session
  # turns (the adoption replica claimed, refused and released every running
  # turn ~40 times a second). Before that, server and sidecar 89e1a1c (main
  # pipeline 7948): tool approvals for
  # session pods. A session's grants name the session, not a turn; parking
  # and audit resolve it to the running turn (409 when none), polls stay
  # bound to the parked turn, and approvals are assigned to the session
  # owner. Before it every `ask` from a session answered 404. On top of
  # 8ecf6f4: SandboxClass `imageRepository` and a per-create `image` digest
  # (repositories own their sandbox image), and 1860310: b81ee80 (Deskplane
  # browser release on task end), the sandbox sweep for creates no launch
  # owns (G18) and the resume of a turn whose pod vanished (G19). Migration
  # 0044.
  # f55ca3b (main pipeline 8182): review fixes for the git identities and the
  # kubernetes grant - `daimyo_<org>_<agent>` usernames with email-checked
  # adoption, membership dedup under an enclosing group, PAT expiry on the
  # UTC day after the grant, a single kubernetes grant per revision, and
  # allowedRepos checked at mint. Sidecar digest unchanged: the fixes are
  # broker/config code only.
  # 9f4cdb8 (main pipeline 8240): agents-as-tools discovery, thread labels,
  # next-turn revision cycling, and fresh harness starts for never-used
  # sessions. Migrations 0047/0048; Agent CRD applied server-side first.
  # e2e02b6 (main pipeline 8297): standalone Schedule resources (managed
  # PUT/PATCH/DELETE routes, Cedar Schedule entity, signed trigger
  # `schedule:<org>/agent/<agent>/<name>`) and task `trigger` in task
  # get/list. Migration 0049; Schedule CRD applied server-side first.
  # 18d6df2 (on e2e02b6; API tests and clippy remote, main pipeline 8326
  # rust-test): managed Schedule/Agent writes retry a stale-resourceVersion
  # 409 caused by the controller's own update right after create.
  # 1c19767 (main pipeline 8342): delegation guardrails and model trust;
  # migration 0050 task-parent lineage. Agent/Org CRDs applied before Helm.
  # ca63eb8 (pipeline 8359, fix 573042b): tool_result content blocks are
  # progress events, not terminal result payloads; session replay can advance.
  # c151904 (main pipeline 9177, all tests green): session background jobs
  # (d5dfb4f; opt-in per agent with sessions.backgroundJobs + budgetUsd) and
  # background agent calls (ecb42b3: an agent tool's `background: true`
  # returns at once; the child's answer arrives as a job-completion turn and
  # warms a cold parent). Migrations 0051-0057; Agent CRD (sessions
  # .backgroundJobs/.budgetUsd) applied server-side before Helm. Before that
  # ca63eb8 (pipeline 8359, fix 573042b).
  # a2a43f4 (main pipeline 9184, all tests green): ask_user (Needs you) -
  # needs_review state events carry the stored `blocked` report, and every
  # task's DAIMYO_MCP_SERVERS names the sidecar's built-in `daimyo` server.
  # No migrations. Before that c151904 above.
  # 19ae53c (main pipeline 9215, all tests green): kata finish waits until a
  # deleted pod leaves the apiserver (5b3fdf7), so an upgrade/relaunch no
  # longer reads a journal manifest the old sidecar's shutdown sync is still
  # rewriting ("no --object URL names .../inc-N-M"). No migrations. Sidecar
  # unchanged. Before that a2a43f4 above.
  # 6943756 (branch fix/pool-hold-and-wait on 19ae53c, MR !18, pipelines
  # 9271/9272): task and session lists no longer hold one engine connection
  # while waiting for a second (the 2026-10-31 pool deadlock), file-input
  # checks reuse the admission transaction, /readyz pings a dedicated health
  # connection, and API/engine pool acquires fail after 5 s. No migrations.
  # Sidecar unchanged. Before that 19ae53c above.
  # 4ca4a4d (main pipeline 9309, all tests green): MR !18 merged into main,
  # so the pool fix above plus main's c2fb823 (Claude's unadmitted
  # notification turn is held; deadlines count from admission start). No
  # migrations. Sidecar unchanged. Before that 6943756 above.
  # 900a38e (main pipeline 9578: images, clippy, fmt green; its tests were
  # auto-cancelled by d561c04's pipeline, the full workspace suite ran green
  # on the dev cluster): wake hints leave PostgreSQL after commit over core
  # NATS (daimyo.wake.<db hash>) instead of NOTIFY, whose commit-time
  # database lock queued notifying commits behind each other's WAL fsync
  # (2026-11-01: multi-second COMMITs, engine pool timeouts). Migration 0058
  # (triggers mark, the pool publishes on release). Only server change since
  # 4ca4a4d. Before that 4ca4a4d above.
  # c4b32a0 (main pipeline 9666, build green; MR !20 CI green after a
  # retried flaky engine job): an idle session whose pod vanished while a
  # turn was queued (a rewind racing the pod watch) relaunches before
  # driving it, instead of sending it to the dead pod's URL and stranding it
  # in `starting` with no pod handle, ignoring cancel (2026-11-01, Orion
  # thread 01M69KHYH1V5Z4DJ041W21FYRK). No migrations. Sidecar unchanged.
  # Before that 900a38e above.
  # 0674804 (MR !23 CI green after retried runner-failure jobs; main pipeline
  # 12176 server image rebuilt after a talos-neo reboot killed it): a session
  # upgrade may raise its background budget (mode still fixed, decreases still
  # conflict); the next key minted on the new revision raises the shared
  # LiteLLM user to the new cap and keeps its spend (2026-11-05: orion moved
  # to $200 and its older sessions could not upgrade). No migrations. Sidecar
  # unchanged. Before that c4b32a0 above.
  # 82ef13c (MR !24 pipeline 13658 green; release pipeline 13659 server and
  # sidecar builds green): CAS-fenced grant delivery over sidecar exec stdin,
  # avoiding stale Kata Secret mounts and renewal 401s. Includes ff87d21's
  # bounded provider waits. No migrations; recycle old session pods after
  # active turns finish to acquire the new sidecar and memory-only live volume.
  # 9bc8d29 (main pipeline 13664: fmt, clippy, rust-test, rust-test-engine,
  # ts-test and the server and sidecar builds green): memory sync works for
  # pods without an `s3` grant. The engine hands the sidecar the server-held
  # storage credential in the grants file's memory section; before this the
  # sync uploaded to a port nothing listened on and no memory document was
  # ever recorded (memory_documents was empty after a month). A sync that
  # fails is now logged and metered as failed, and a search on a store with
  # search off says so. No migrations. Deploy with the matching sidecar;
  # recycle old session pods after their active turns finish. Before that
  # 82ef13c above.
  # a44614a (main pipeline 13704: fmt, clippy, rust-test, rust-test-engine,
  # ts-test and the server build green): Agent.spec.harness.agents names omp
  # task-agent definitions, files agents/<name>.md of the pinned ConfigBundle,
  # compiled into the revision (AgentDefinitionInvalid for a missing file,
  # HarnessUnsupported for other kinds). Needs the matching Agent CRD
  # (daimyo_agent_crd, from the sibling checkout) applied first, or the
  # apiserver prunes the field. No migrations; sidecar unchanged. Before that
  # 9bc8d29 above.
  # ae99644 (main pipeline 14343: fmt, clippy, rust-test, rust-test-engine and
  # the server build green): the audit chain reads an org's newest hash by one
  # descent of audit_org_id_idx, whatever plan Postgres caches. Before it the
  # cached generic plan walked audit_pkey backwards, so an org idle for days
  # (qa after four, about a million rows behind) took about a minute per
  # audited request and every other request of that org answered 503 `lock
  # timeout`. The only Rust change since a44614a. No migrations; sidecar
  # unchanged (its build in that pipeline hit a full runner disk). Before that
  # a44614a above.
  # 0304c77 (merge request !26 pipeline 15956 and main pipeline 15970: fmt,
  # clippy, rust-test, rust-test-engine and the server build green): a memory
  # dream takes a `user` and consolidates that person's namespace
  # (users/<person>) from their documents and their own sessions and tasks;
  # approval writes that namespace only. Without `user` a dream is unchanged.
  # The only Rust change since ae99644. No migrations; sidecar unchanged.
  # 0143d79 (merge request !28 pipeline 16385 and main pipeline 16400: fmt,
  # clippy, rust-test, rust-test-engine, ts-test and the image builds
  # green), with the sidecar and omp harness below: a memory sync names the
  # version each change started from, and the engine line-merges an edit of
  # a document the store changed meanwhile instead of replacing it (a
  # session's stale copy no longer undoes a correction); the answer lists the
  # store's current documents so the sidecar brings newer versions into the
  # mount. Dreams read documents' write times and now; GET
  # .../memory-stores/{store}/dreams and MCP memory_dream_get. A turn whose
  # session spend cannot be read is retried for 5 minutes instead of failing
  # as "the session background budget is spent". No migrations.
  # 313e4cd (merge request !29 pipeline 16667 green; main pipeline 16700
  # server build green): a task or session may list, read, approve and deny
  # the dreams of a store it mounts write, in the namespace that mount
  # resolves for its caller, and may not start one. Before it every dream
  # request from an agent was policy-denied. The only Rust change since
  # 0143d79. No migrations; sidecar and harnesses unchanged.
  # ff23dc1 (pushed to main; pipeline 16725: clippy, rust-test-engine and
  # the server build green, fmt red on line wrapping fixed in the next
  # commit, rust-test still running when this was pinned): the dreamer is
  # given conversations, not event logs. Each archived turn is rendered as
  # what the person said (the task input, which the event log never held),
  # the tools called and the agent's text; a session's turns are one entry,
  # windowed by when they ended; tool results are left out. Before it the
  # dreamer never saw the person's own messages. No migrations; sidecar and
  # harnesses unchanged.
  # ad11b91 (pushed to main; pipeline 16798: fmt, clippy, scripts-test and the
  # server build green): a dream's input is files, not one prompt. The engine
  # writes every document, every conversation and every tool call in full
  # under users/<person>/dreams/<dream>/ and hands that to the dreamer as a
  # file input; the dreamer has file tools, keeps notes on disk, and may
  # answer `error`, which fails the dream. Before it the 2026-11-23 dream had
  # 635 KB in one prompt, lost the documents to context summarizing and was
  # recorded as applied with 0 changes. Also in this image: sessions:import
  # (21e8754) and dream revert (14e390a, migration 0059, applied at start).
  # Sidecar and harnesses unchanged.
  # 68f0507 (main pipeline 16838: fmt, clippy, rust-test, rust-test-engine and
  # both builds green): the engine's upkeep loop dreams every store's
  # namespaces daily (migration 0060, `[memory.upkeep]` below); a dream's tool
  # calls are one file per conversation; and a fetch list over 96 KiB is
  # mounted from the grants Secret instead of riding in the init container's
  # argument, which Linux refuses over 128 KiB (the ad11b91 dream of
  # 2026-11-23 had about 320 input files and its pod failed at start). Needs
  # the sidecar below for `inputs --list-file`.
  # f08e576 (main pipeline 16882, server build green; the only Rust change
  # since 68f0507): the built-in dreamer asks the scheduler for 100m CPU and
  # 512Mi and keeps its limits. Asking for 1 CPU and 2Gi left its pod Pending
  # on the full kata-reclaim nodes until the dream failed to start.
  # a8e6cb4 (main pipeline 17027: fmt, clippy, scripts-test and the server
  # build green): a dream's candidate set is checked for lost facts by a
  # second platform agent, memory-checker, before it can be applied, and the
  # lines it names are kept in kept.md (migration 0061); the dreamer's prompt
  # says to lose nothing; and a service is never given a person's sub
  # (4abb690). The first consolidation of the operator's memory dropped over
  # 100 facts from the 32 files it deleted and was denied.
  # be1a00c (main pipeline 17045: fmt, clippy, ts-test, rust-test-engine and
  # the builds green): the dreamer names the files it wrote in its answer
  # ({"$file": path}) and the harness reads them in, since a rewrite of ten
  # documents did not fit the one answer a model gives (two dreams submitted
  # five and one of ten); `[memory] dreamerImage` (below).
  # f655f23 (the Rust tree main pipeline 17263 tested green: fmt, clippy,
  # rust-test, rust-test-engine; images built by 17261). Since be1a00c:
  # - observer: the platform agent memory-observer notes what a conversation
  #   added into journal/<day>.md once it has been quiet 10 minutes
  #   (migration 0062), so another agent knows it the same day;
  # - the dreamer keeps MEMORY.md, the index every agent is given, and files
  #   the journal; the checker answers with a ledger and every line it does
  #   not vouch for is kept;
  # - a memory agent's task is read only by whoever it runs as (in qa one
  #   eval person could read another's dreamer task and its documents);
  # - recall: finished turns of agents that mount a store are indexed
  #   (migrations 0063, 0064) and searched with POST /v1/recall:search under
  #   the store's memory::read; POST /v1/recall:forget takes passages out;
  # - a launch the API server dropped the connection under is retried three
  #   times (8 of 799 tasks failed `start` that way on 2026-11-23).
  # 7cbc526 (main pipeline 17317 green). Only the server changed since f655f23:
  # - recall and memory_search rank the text pass by how rare the matched
  #   words are, embed the question behind `embeddingQueryPrefix`, and have
  #   `rerankModel` order what both passes found; memory_search places a
  #   document by its best chunk;
  # - a deleted document leaves the memory indexer's queue. It stayed owed
  #   for good, and since the consolidation of 2026-11-23 deleted 32
  #   documents (one batch) nothing was indexed: the journal of 00:17 UTC on
  #   the 24th was never searchable on f655f23.
  # e86e3c3 (main pipeline 17364 green, migration 0065). Server only:
  # - memory_search by a task that names no user reads the namespace its own
  #   mount maps to. On a per-user mount it read the shared namespace, so
  #   every agent of the personal store found nothing;
  # - recall's indexer reads a queue a trigger on `tasks` fills. Its query
  #   over every finished task took 4.7 s every 30 s here with nothing owed;
  # - the observer keeps its entries in a file (2 of 30 observations of 500
  #   turns failed `schema` on a list too long for one answer);
  # - the reranker reads fifteen passages a pass, not thirty, and is waited
  #   for 8 s: a search took 6.2 s at the median on 7cbc526.
  # 687283e (main pipeline 17483 green, migration 0066). Server only:
  # - a dream or an observation finds its turns in the task rows. It listed
  #   the bucket under every mounting agent's prefix: 35 to 45 s a start in
  #   org qa, and two starts of the first nightly eval timed out;
  # - the memory agents are not given ask_user. Two of that run's 120
  #   observers asked a question, which fails the observation.
  # a3355c6 (main pipelines 17498 and 17499 green, migration 0067). Server
  # only: embeddings are pgvector `vector`s, searched exactly by its cosine
  # distance. The cosine was SQL over real[]: 0.6 s of a recall search for
  # the operator's 4,800 chunks. 0067 needs the `vector` extension, which the
  # database's owner cannot create: Helm 145 (2026-11-24 10:25 UTC, the chart
  # at 92677e7 with the server still 687283e) had CloudNativePG create it
  # through the chart's `Database` object daimyo-pg-daimyo. Chart first, then
  # this pin: the other way round the migrate hook fails.
  # 59074db (main pipeline 17549 green). Server only:
  # - the text pass of recall and of memory search keeps one plan. The plan
  #   a prepared statement gets after five uses on a connection took 8.7 s
  #   here where the first five took 0.12 s, so in steady state every
  #   search was slow;
  # - a dream or observation still `pending` after 15 minutes is recorded
  #   failed. A start whose request was dropped before its task was admitted
  #   held its namespace from upkeep for two days (d11f0e3, not released on
  #   its own).
  # d4a9c73 (main pipeline 17571 green). Server and sidecar together, CRD
  # first: Agent gains `mounts` (claims under /mnt/<name>), `mcp.files`
  # (a tool argument names a file by path and the sidecar moves the bytes)
  # and `http.internal` (a grant only the sidecar may use). See daimyo
  # docs/ops/upgrades.md "Tool files and mounts".
  # a4ecc32 (main pipeline 17600: every check and both builds green). One
  # change since d4a9c73, in the sidecar and in the note the server compiles
  # into a harness agent's system prompt: `memory_search` also answers the
  # four best passages of the person's past conversations, as
  # `conversations` beside the documents. Agents searched the documents and
  # those held under half of what the person had told them, where what was
  # said held most of it.
  # 01abd3c (main pipeline 17624: every check green, the server build on its
  # second run after the first hit the job's hour). Server only, no
  # migration: `daimyo_launch_stage_seconds{org,stage}` says where each launch
  # that reached readiness spent its time (create, schedule, sandbox, init,
  # containers, ready from the Kata backend; prepare and total from the task
  # supervisor). A one-shot launch here had a median near 6 s and one in
  # eight waited over a minute, with nothing to say which part that was.
  # 3517217 (main pipeline 17865: every check green). Server only, Org CRD
  # first (daimyo_org_crd): the org's issuer exchanges a workload token for
  # one addressed to another audience (RFC 8693, `POST /orgs/<org>/token`),
  # between the audiences `Org.spec.tokenExchange` names and no others. See
  # daimyo docs/ops/upgrades.md "Token exchange". The commit after it in this
  # image changes the molecule runner only.
  # 312d3ce8 (main pipeline 18058; rust-test-engine's tracing test passed on
  # retry). Server and the SandboxClass CRD's description, no migration: an
  # `imageRepository` ending in `/` admits every repository under it, so one
  # class serves a whole group (Cicada decision 123).
  # ed1b048 (MR !30 pipeline 18105 green; main pipeline 18123: fmt, clippy,
  # rust-test-engine and the server build green). Server only, Agent CRD
  # first (daimyo_agent_crd), no migration: `auth: {gitlab: {}}` on an http
  # or mcp grant sends the task's per-agent GitLab PAT with `read_api` added,
  # so an agent reads the GitLab REST API as daimyo_<org>_<agent> instead of
  # a static token in OpenBao (Topaz's `gitlab` grant). See daimyo
  # docs/ops/upgrades.md "GitLab API grants".
  # 20839f13 (main pipeline 18243, every job green). Server and the Org CRD
  # (daimyo_org_crd first), no migration: `Org.spec.git.author` sets
  # GIT_AUTHOR_* and GIT_COMMITTER_* on an orgToken org's task and session
  # pods, so every commit its agents make records that one author.
  # d57b88f4 (main pipeline 19231, fmt/clippy/build/helm-test/rust-test/
  # rust-test-engine/ts-test/python-test/build:daimyo-server/build:harness-strands
  # green). Server, Agent CRD (daimyo_agent_crd first) and Org CRD
  # (daimyo_org_crd first), no migration: adds `HarnessKind::Strands`
  # (`kind: strands`), `systemPromptMode: "replace"` (omp & strands) and
  # `harness.timezone`, plus `d05b3afe`/`7b97a421` (`Org.spec.litellm.team`,
  # `GET /v1/me/orgs`).
  # b12d7cb (main pipeline green): Server and the Agent CRD
  # (daimyo_agent_crd first), no migration: an Agent's `git.author`
  # attributes its commits over the org's author and the per-agent GitLab
  # user (Cicada decision 126); an org's `git.author` now also applies in a
  # perAgent org.
  # ccce7355 (main pipeline 19283, 14/14 jobs green; includes bc440def):
  # MCP 2026-07-28 Tasks (SEP-2663), Events (SEP-3415 poll/stream/webhook),
  # and unbuffered SSE / notifications/progress on stateless POST /mcp.
  # Includes forward-only migration 0068_mcp_event_subscriptions.sql (runs in
  # the daimyo-migrate pre-upgrade Job).
  # 9b80dc81 (main pipeline 19397: fmt/clippy/build/helm-test/scripts-test/
  # rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server green):
  # replaces full-table outbox_org_id_idx with partial index
  # outbox_mcp_events_idx (migration 0069_outbox_mcp_events_idx.sql, 200 kB)
  # so MCP workflow.events / approval.events poll & stream avoid scanning
  # 10M+ audit/task outbox rows. Also includes 1d2dd7ed (molecule pin 712f313).
  # 603e7ade (main pipeline 19513, every job green): memory stores owned by a
  # person or shared, attached per workload (SPEC-0004): no perUser mounts;
  # memory_attachments; memory::attach; schedules, triggers and agent steps
  # declare stores; POST /v1/orgs/{org}/memory-stores:split-users. Migrations
  # 0070 (memory_stores.owner, memory_attachments) and 0071 (schedules.memory)
  # run in the pre-upgrade Job. Also launch-stage labels (org, agent, workload)
  # and daimyo_session_cold_resume_stage_seconds.
  # 1e13c3de (main pipeline 19571: fmt/clippy/build/helm-test/scripts-test/
  # python-test/ts-test/build:daimyo-server and daimyo-api/sessions tests green):
  # add finite indexed GET /v1/sessions/{id}/events/recent and
  # GET /v1/tasks/{id}/events/recent endpoints (?limit, ?after, ?kinds).
  # Also includes c7d9a752/cc5bdde4 (molecule artifact upload + onLost: resume).
  # 0e4d2513 (main pipeline 19638: fmt/clippy/build/rust-test-engine/
  # build:daimyo-server green; 89/89 daimyo-api unit tests green): fix
  # nested-connection pool deadlock in Sessions::get and Admission::get
  # (matching list()) and add standard REST comma-separated ?id= filter
  # (max 200) to GET /v1/sessions and GET /v1/tasks. No migrations.
  # 476df47c (main pipeline 19911: fmt/clippy/build/helm-test/scripts-test/
  # rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server green):
  # typed `LaunchError::MissingComponent` and retired-component fallback so
  # cold sessions and durable tasks pinned to a retired molecule component
  # digest launch on the pool's current `[harness.images].molecule` while
  # preserving their pinned revision config; also includes bbe195d4
  # (per-operation harness overrides + migration 0072, Agent CRD updated) and
  # 9289011e (API-managed Workflow/ConfigBundle apply/delete + Workflow CRD
  # and RBAC updated).
  # 8c0c9e09 (main pipeline 19916: fmt/clippy/build/helm-test/scripts-test/
  # rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server green):
  # covering cold-snapshot fast path on normal cold resume when a session's
  # multi-increment journal chain is larger than its proven covering snapshot
  # (`workspace-N.tar.zst`), skipping stale S3 increments. No migrations.
  # 1e39e1d6 (main pipeline 19935, every job green). Server only, no
  # migration: the outbox publisher deletes each row JetStream acknowledged
  # (the table had kept every event: 10M rows, 11 GB), and task, session and
  # audit archives are written as zstd `*.jsonl.zst`. After the roll, purge
  # the rows published before it (daimyo docs/ops/upgrades.md "Outbox rows
  # deleted on publish").
  # 68139604 (main pipeline 19954, all server/sidecar/nix/test jobs green):
  # always-on static Nix in Kata pods (config.nix + prepull DaemonSet), G16
  # journal build/cache excludes (sidecar), GET /v1/orgs/{org}/bundles/{bundle}
  # + Cedar Action::"bundle::read", and G12 batched costUsd on TaskView. No
  # migrations or CRD changes.
  # b4a307e0 (main pipeline 20032, 14/14 jobs green; includes 3100a001):
  # bump default max_event_bytes from 64 KiB to 384 KiB, add
  # spec.harness.fallbackModels (CRD, compiler, broker, sidecar, molecule),
  # and stream OpenAI SSE chunks in daimyo-conformance for strands. Apply
  # daimyo_agent_crd first; no SQL migrations.
  # a428b076 (main pipeline 20141 build:daimyo-server + pipeline 20142
  # fmt/clippy/build/helm-test/scripts-test/python-test/ts-test/daimyo-api
  # green; includes c6130425..cadc79b0): S3-backed ConfigBundle versions
  # (`storage: {key, sha256, skills}` alongside inline `contents`, CEL-validated,
  # transparent inline->S3 offload on publish). Apply daimyo_configbundle_crd
  # first; no SQL migrations.
  # Server 2184703e (main pipeline 20215): workflow-runner/job 8h deadline so Workflow.spec.timeout governs script runs.
  # Server 7fd91b17 (main pipeline 20228): explicit 2 MiB body limit on
  # POST /v1/sessions/{id}/tool-approvals, with 413 in the OpenAPI spec.
  # aedbaaf0 (main pipeline 20304): mid-turn steering and memory recall.
  # 52405827 (main pipeline 20374): maintain session grants during active turns (>8h).
  # 5e925572 (main pipeline 20686): explicit steer=false queue mode, TurnDoc.steer metadata, SessionDoc.steer capability, and steer_delivered/steer_fallback events.
  # 0c3b1bda (main pipeline 20778: fmt/clippy/build/helm-test/scripts-test/rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server green):
  # workflow primitives for Inquest v2 — parameterized WebhookVerify::HmacSha256 (Grafana 13.2 native),
  # per-key trigger lock/cooldown + Postgres-durable batchWindow/batchMaxEvents (migrations 0075/0076),
  # 0-LLM StepKind::Call (http/mcp) with GrantAuth::OAuth2ClientCredentials, and sanitize_markdown CEL helper.
  # CRDs (Org, Agent, Workflow) applied server-side first. Server only; sidecar and molecule unchanged.
  # c7735553 (main pipeline 21026, all 14/14 jobs green; includes d616e073..c7735553):
  # SPEC-0005 runtime swarms (Stage 0 ownership/external-memory guards, runtime-partitioned
  # hot-session/active-task quotas, Stage 1B CAS work items/SSE/MCP tools, Stage 2 addressable
  # sessions/keyed swarms/durable alarms, Stage 3 bounded swarm workflow step + CEL key helpers)
  # and optional static env map on SandboxClassSpec. Forward-only migrations 0077-0081 (run in
  # pre-upgrade daimyo-migrate Job); Agent, SandboxClass, and Workflow CRDs applied server-side first.
  # 95e6dfe0 (main pipeline 21121: fmt/clippy/build/helm-test/scripts-test/python-test/ts-test/build:daimyo-server green;
  # full daimyo-types/config/workflow/engine swarm & spend suites green on daimyo-dev):
  # nested condition/map CEL scoping fix, atomic session->swarm settled_spend_usd rollup,
  # SwarmStep.onBusy (queue|inject|drop) FIFO queue admission, and SwarmStep.outputSchema
  # live in-turn enforcement + typed steps.<id>.output.result. Zero DB migrations;
  # Workflow CRD applied server-side first. Server only.
  # 22737b9f (main pipeline 21128: fmt/clippy/build/helm-test/scripts-test/rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server job 76604 green):
  # Kata coding substrate Phase 0+1 (combined bootstrap fast-path, Ceph RBD CoW session
  # workspaces with 24h hybrid VolumeSnapshot compaction + fork/rewind, AgentSandboxBackend
  # warm-pool claims, forward-only migration 0082_session_workspace_volumes.sql) and Molecule
  # hardening (scoped delivery_id dedup, runner-wide 429 retry/cooldowns, schema MaxTurns
  # recovery, single-fence JSON extraction, OTel/metrics, HA StatefulSet + PDB + warm cache).
  # d4bd34e1 (main pipeline 21178: all checks/tests + build:daimyo-server job 76788 green):
  # lifts legacy tools.bash=false compiler refusal for Molecule agents (enforced natively via
  # shell_enabled in so/molecule 4eed94ae). Zero DB migrations; paired with molecule below.
  # be70253b (main pipeline 21198: fmt/clippy/build/helm-test/scripts-test/rust-test/rust-test-engine/python-test/ts-test/build:daimyo-server job 76856 green):
  # MoleculeBackend::locate and finish treat an unreachable raw ephemeral Pod IP absent from
  # a healthy resolved runner pool as gone (auto-recovering hot sessions across runner pod
  # replacements while still preserving draining pods and DNS outage retries). Server only.
  # b21ca2bf (main pipeline 21208: all checks/tests + build:daimyo-server job 76907 green):
  # immutable content-addressed workflow spec snapshots (additive migration 0083_workflow_snapshots.sql,
  # per-run spec_hash pinning, fail-fast + orphan cleanup on unrecoverable legacy null-hash/missing
  # snapshots, and pending/running step orphan reconciliation). Server only (standalone Release A).
  # 832f768b (main pipeline 21223: build:daimyo-server job 76968 green):
  # shared fork/parent prompt cache affinity (`LaunchSpec.cache_affinity` resolved to root session
  # across `forked_from` / `parent_session` chains, cycle-guarded max depth 32). Zero DB migrations.
  # 6f809e39 (main pipeline 21238: all checks, rust-test, rust-test-engine #77054, build:daimyo-server #77030 green):
  # optional `msg` field on `AgentEvent::ToolCall` so trace consumers correlate tool-only turns directly to LiteLLM spend logs. Zero DB migrations.
  # e19e69fd (main pipeline 21501 build:daimyo-server #78034 green, test fix 364f56b6):
  # NATS TLS/mTLS (`caFile`, `clientCertFile`, `clientKeyFile` for `verify_and_map: true`) and configurable
  # `[nats.streams]` (`replicas`, `tasksMaxAge`, `workflowsMaxAge`, `auditMaxAge`, `triggersMaxAge`). Zero DB migrations.
  # d152ae9b (main pipeline 21508 build:daimyo-server #78088 green):
  # populate optional `GrantsFile.org` on minted workload grants for built-in workload `sandbox_*`
  # MCP tools (WS-9 #2; paired with sidecar + molecule below). Zero DB migrations; zero CRD changes.
  # 4ab4498b (main pipeline 21655, build:daimyo-server #78631): apply monthly
  # project and organization limits to new session turns. No database migration.
  # fa67426c, build:daimyo-server job 95513.
  # 20ec3a82 (main pipeline 25305, build:daimyo-server job 96043): MachineState.onFailure,
  # multi-approval await, dedicated Cedar workflow::signal, chain-owned approval continuation. No DB migration.
  # 9d972e07 (main pipeline 25419, build:daimyo-server job 96302): per-session ordered
  # NATS log daimyo.<org>.sessionlog.<session> in stream SESSIONLOG-<org>. No DB migration.
  # 8ed6e932 (main pipeline 25512, build:daimyo-server job 96745): decode i64-fitting JSON
  # integers as CEL Int in daimyo-expr + GET /v1/workflow-runs (df9f453f). No DB migration.
  # 6c8742c2 (main pipeline 25805, build:daimyo-server job 97771): P0/P1a/P1b + V1-V5
  # layered verification (migrations 0108-0119; PG19 extensions guarded by IF EXISTS).
  # 0e1bbb4c (main pipeline 26026, build:daimyo-server job 98667): Batch 1 + Batch 2
  # machine primitives (atomic swarm bootstrap, external triggers, requestBoardMany, 0-LLM call).
  # 8726f867 (main pipeline 26153, build:daimyo-server job 99195): migration 0127
  # (machine_trigger_subscriptions grants), skip legacy JobKind::SwarmItem delivery for active
  # Session Machines, and skip board::end_turn premature abandon for active Session Machines.
  # 8a50786f (main pipeline 26301, build:daimyo-server job 99733): stamp daimyo.shdr.ch/sandbox-class
  # label on direct sandbox Pods and SandboxClaim/additionalPodMetadata for per-class CNP scoping.
  # adfc9da3 (main pipeline 26521, build:daimyo-server job 100707): swarm sandbox, git-only
  # proxy port, push fence, requestApproval/approvalResolved, vfs. Migrations 0129-0133.
  # c640e258 (job 100993) isolates outbox effects and commits board changes with their receipts.
  # db63656d adds execution history and checkpoint recovery (0134–0135).
  # Roll out readers before enabling compressed journals.
  # 3d1a9436 (pipeline 26641) adds cancellation tracking (0136) and model continuation.
  # bdfa92ea (pipeline 26708) gives each swarm slot private /tmp and /var/tmp volumes.
  # d44374fb (pipeline 26840) drains swarm pods after repeated reset failures (0137).
  # 12ecb39d (pipeline 26893) adds swarm lifecycle controls and workflow leases (0138-0140).
  # e93d3a84 (pipeline 26958) adds board dependency and group projections and named outbox receipts.
  # 7c139ad6 (pipeline 27008) adds operation selection, CEL bindings, action groups and launch retries (0141).
  # 0a894058 (pipeline 27026) adds purpose-bound taskToken auth on workflow/machine calls, YAML 1.1 CRD fix, and call attempt fences.
  # 1d746c4d (pipeline 27035) adds owned swarm steps and workflow chain leases (0142).
  # f33c0e39 (pipeline 27136) adds HarnessKind::Agy (self-authenticated personal agy harness) and RoleSpec.agents failover with quota cooldown.
  # 512d878d (job 104248) preserves the strongest context policy until the next runTurn.
  # 1756ec41 (pipeline 27390) records swarm origins and workflow ownership transfers (0143).
  # 003fa7ee (pipeline 27590, job 105177): map inline A2A ArtifactUpdate frames
  # (e.g. capabilities_snapshot) to AgentEvent::Artifact with inline data and
  # best-effort TaskArchive persistence (/v1/tasks/{id}/artifacts/{name}.json).
  # d610d9d4 (pipeline 27921) settles refused machine calls and preserves ambiguous writes for reconciliation.
  # 387400b7 (pipeline 28899; server built from 3b63c50d in pipeline 28651, job 108587) adds supervised
  # v2 machines, member /work in the journal and board settlements for workflow members (0144-0147).
  # grantEgress stays off. To go back, pin d610d9d4 with migrate.enabled=false: its migrate hook
  # does not know 0144-0147.
  # 43e81c72 (main pipeline 28993, build:daimyo-server job 109632): the TASKS stream retains machine
  # and data store events, board item paging and filters, attached data stores in pod grants. No
  # migrations since 387400b7; to go back, pin sha256:5d3788d4.
  # e43cc3a4 (build:daimyo-server job 111083, pipeline 29374; the same Rust code passed every check as
  # ed4aaf4c in main pipeline 29495): workspace saves no longer hang, a
  # workspace whose save keeps failing is archived and freed (0148), starts queue for room and a slot
  # is held for a turn (0149), harness load is counted only when a pool recruits. To go back, pin
  # sha256:a5dcb7f1 with migrate.enabled=false: its migrate hook does not know 0148-0149.
  # 69e0c4bf (main pipeline 31882, build:daimyo-server job 119166): MR !120 resting->waiting
  # cap-bypass fix (lease_groups), SSE NUL replacement, VFS hash fix, swarm sandbox status,
  # optional mcp.onDemand CRD/compiler support. Zero migrations since e9dc5603 (latest 0151).
  # 403fa66c (main pipeline 32195, build:daimyo-server job 120790): !133 flat_view partial indexes
  # and redundant-query/pool-hop cuts (concurrent migrations 0152-0156, -- no-transaction),
  # !134 exclude group waiters from wait_edges + fallback turn fairness keys, !135 CI move to
  # build-stack-protected, and 8de7cbd9 swarm metadata.attribution propagation onto gen_ai.model spans.
  # 50353210 (main pipeline 32331, build:daimyo-server job 121482): !138 AgentStep priority &
  # fairnessKey (CRD + admission/workflow wiring), cf9c0740 authorized step outputs & attempt
  # numbers, 1e290d35 sidecar observability / abandoned-save recording. Zero new migrations.
  # b695ae7d (main pipeline 32360, build:daimyo-server job 121646): !139 clamp session-turn
  # tasks.deadline to min(row.expires_at, now + op.deadline) and add 'pending' to cancel_running.
  # Zero new migrations; zero CRD changes. Pairs with so/cicada!182 operations[].deadline.
  # fd80464f (main pipeline 32632, build:daimyo-server 122994, native 122993 incl. daimyo-exec v2).
  # 2e0aa4d0 (main pipeline 32781, build:daimyo-server 123623, native 123622).
  # fdd196f0 (main pipeline 33911, build:daimyo-server 129695): !183 + migration 0164.
  # e0b27ea5 (main pipeline 34046, build:daimyo-server 130323): !187 allowPushOptions.
  # e7a9760c (main pipeline 34186): !188 + migration 0165.
  # cac5635d (main pipeline 34247): !189.
  # dd4a96cd (main pipeline 34370): !190 + !191.
  # 0cba7843 (main pipeline 34551): !193.
  # b1c7c8ad (main pipeline 34832, build:daimyo-server): !192 compiled swarm members, !197
  # supervision evidence, !200 Agent Compiled observedGeneration, !196 machine item wait + migration 0166,
  # then 26adc8eb..b1c7c8ad (recovery scan, abandoned reads, event subscriptions; no new migrations).
  # 0f204637 (main pipeline 35260, server job 135821). Batch task reads and scope expiry to selected grants (!215). Migration 0167.
  # 70a23bc9 (main pipeline 36034, server job 139455): restricted Git writes on molecule (!219), model
  # gateway grant (!126, off), slot-loss reports (!202, additive migration 0168), approval withdrawal,
  # bounded workspace transfers (!220), command deadline (!214), mid-turn steers. Migration 0169 is not
  # additive, so a plain revert fails.
  # daimyo_server_tag lives in daimyo_release.tf.
  # Sidecar c151904 (main pipeline 9177): x-session-id on model calls
  # (ac0aaf3, previously released alone as sidecar-1030a), background-job
  # origin identities, and the `agents` server's `background` argument.
  # Before that sidecar-1030a (dd1abce = 7f40da5 + ac0aaf3, pipeline 9132).
  # Sidecar a2a43f4 (main pipeline 9184): the built-in `daimyo` MCP endpoint
  # serves ask_user on every task (one accepted ask per turn) and Claude's
  # permission-prompt server is renamed `daimyo_permission`; ships with the
  # claude-code harness below, which uses the new name. Before that c151904.
  # Sidecar c8b2f5c (main pipeline 9451): a proxied MCP grant's standalone
  # notification stream (GET /mcp) is answered 405 locally. The LiteLLM MCP
  # gateway caps one caller (the org's shared key) at 100 live sessions and
  # counts a held stream as in flight, so sessions were never evicted and new
  # pods lost every gateway server to 429s. omp 18.14.1 treats the 405 as "no
  # stream" and keeps the server. Only change since a2a43f4. Applies to task
  # pods started after the release. Before that a2a43f4 above.
  # 82ef13c: read-grants / install-grants use a locked compare-and-swap on
  # /grants-live; uncertain installation keeps candidate keys valid until
  # reconciliation. Deploy with the matching server above.
  # 9bc8d29: serves the S3 endpoint on 15007 from the memory section's
  # storage credential when the pod has no `s3` grant, and reports failed
  # mounts in the sync result. Deploy with the matching server above.
  # 0143d79: merge-aware memory sync (base versions, the store's current
  # documents fetched into the mount with their write times as mtime, every
  # tick reports), `memory-sync` asks the running syncer over
  # POST /memory/sync, and the sidecar mounts write stores read-write.
  # Deploy with the matching server above; applies to pods started after.
  # 68f0507: `inputs --list-file <path>` reads a mounted fetch list (zstd when
  # the name ends .zst). Nothing else changed since 0143d79.
  # f655f23 (pipeline 17261 build:daimyo-sidecar): the built-in `daimyo` MCP
  # server serves recall_search beside memory_search when the pod mounts a
  # store. Applies to pods started after the release.
  # d4a9c73 (pipeline 17571 build:daimyo-sidecar): tool files, `$file` and
  # `$out` arguments, internal http grants and /mnt mounts. Pinned with the
  # server above, before any agent declares an internal grant.
  # a4ecc32 (pipeline 17600 build:daimyo-sidecar): memory_search asks the
  # recall route too. Applies to pods started after the release.
  # 603e7ade (main pipeline 19513 build:daimyo-sidecar): same tree as the
  # server; includes f3fb2c5e's MCP glob allowlist (live before this as an
  # uncommitted pin). Applies to pods started after the release.
  # 68139604 (main pipeline 19954 build:daimyo-sidecar): G16 journal archive
  # excludes build/cache dirs (node_modules, target, .bun, .cache, .cargo,
  # .svelte-kit, dist, build, .next, .turbo, __pycache__, .venv). Applies to
  # pods started after the release.
  # b4a307e0 (main pipeline 20032 build:daimyo-sidecar): transparent cooldown
  # failover across spec.harness.fallbackModels on retryable upstream errors
  # (429/5xx/401..403/transport; never on BudgetExceededError or 400).
  # 7fd91b17 (main pipeline 20228 build:daimyo-sidecar): an approval request
  # over the 2 MiB body limit is refused before it is sent, and the refusal
  # says the call was too large to approve instead of "approval denied".
  # aedbaaf0 (main pipeline 20304): mid-turn steering.
  # c7735553 (main pipeline 21026 build:daimyo-sidecar job 76153): SPEC-0005 swarm & alarm
  # MCP tools on the built-in daimyo server.
  # 22737b9f (main pipeline 21128 build:daimyo-sidecar job 76605): Kata Phase 0 fast-path
  # (streaming zstd archive unpack, parallel file inputs, combined `bootstrap` init command,
  # `event_only` journal sync on CoW workspace PVCs) and cross-platform archive mode bits.
  # 6f809e39 (main pipeline 21238 build:daimyo-sidecar job 77031): optional `msg` on `AgentEvent::ToolCall`.
  # d152ae9b (main pipeline 21508 build:daimyo-sidecar #78089 green):
  # expose built-in `sandbox_{create,exec,read_file,write_file,delete}` MCP tools on `/daimyo/mcp`
  # when `GrantsFile.sandboxes` is non-empty (WS-9 #2; bounded SSE collection + per-op timeouts).
  # sidecar 3614c746 (main pipeline 22518): Cicada v2 foundations (MR !44): budgets, command tasks, fences,
  # revocation reconciler, migrations 0092-0096, CRD schema updates.
  # sidecar 6c8742c2 (main pipeline 25805, build:daimyo-server job 97771): P0/P1a/P1b
  # lease-bound grants, store tools, context isolation, and swarm sandbox use.
  # sidecar 0e1bbb4c (main pipeline 26026, build:daimyo-server job 98667).
  # sidecar adfc9da3 (main pipeline 26521, job 100707): also carries the static /daimyo-exec
  # that swarm sandbox pods install (sandbox.execImage defaults to this image).
  # db63656d writes compressed, indexed journals. Keep compatible readers on rollback.
  # 43e81c72 (main pipeline 28993, build:daimyo-server job 109632): swarm_item_get, paged
  # swarm_item_list and data store tools on /daimyo/mcp.
  # 69e0c4bf (main pipeline 31882, build:daimyo-server job 119166): journal edits keeping size+mtime.
  # 403fa66c (main pipeline 32195, build:daimyo-sidecar job 120792): rebuild from main with
  # 8de7cbd9 metadata.attribution contract/telemetry support.
  # 50353210 (main pipeline 32331, build:daimyo-sidecar job 121484): includes 1e290d35 sidecar
  # CPU throttling & workspace save cost measurements + failed-save recording on caller abandon.
  # b695ae7d (main pipeline 32360, build:daimyo-sidecar job 121648): rebuild from main (!139
  # only touches crates/daimyo-engine/src/session/mod.rs and tests/sessions.rs).
  # fd80464f (main pipeline 32632, build:daimyo-sidecar 122996).
  # fdd196f0 (main pipeline 33911, build:daimyo-sidecar 129697).
  # e0b27ea5 (main pipeline 34046, build:daimyo-sidecar 130325).
  # e7a9760c (main pipeline 34186).
  # cac5635d (main pipeline 34247): !189 (includes daimyo-exec git low-speed defaults).
  # dd4a96cd (main pipeline 34370): !190 + !191.
  # 0cba7843 (main pipeline 34551): !193.
  # 70a23bc9 (main pipeline 36034, build:daimyo-sidecar job 139457): model gateway route, journal
  # upload retry, slot identity check in daimyo-exec.
  # daimyo_sidecar_tag lives in daimyo_release.tf.
  # 68139604 (main pipeline 19954 build:daimyo-nix): always-on static musl Nix
  # 2.34.10 runtime mounted into every Kata task and session pod under
  # /opt/daimyo/nix (with writable /nix emptyDir outside /workspace).
  # daimyo_nix_tag lives in daimyo_release.tf.
  # omp and claude-code d561c04 (main pipeline 9647, harness builds green;
  # MR !21 CI green): a reply whose last model call failed with nothing
  # after it (omp gives up on a revoked key's 401) fails the turn with that
  # error instead of succeeding with empty text. Applies to task pods
  # started after the release. Before that 900a38e:
  # omp and claude-code 900a38e (main pipeline 9578, harness builds green;
  # SDK suite 352/353 locally, the one failure also red on main): a session
  # whose CLI died (budget stop, crash) answers the engine's job inventory
  # empty instead of "session CLI is not running", so the next turn is
  # dispatched and respawns the CLI rather than staying pending forever.
  # Applies to task pods started after the release. Before that 1b73524:
  # omp and claude-code 1b73524 (main pipeline 9491, ts-test + harness builds
  # green; rust-test-engine red on untouched engine tests): session jobs carry
  # the engine's scoped id, so a nested subagent's parentJobId resolves
  # (every nested omp registration was 409 "parent job is not registered",
  # failing the turn and every later turn of the session); a refused job no
  # longer fails later turns; a spent budget fails as `budget`, not "session
  # CLI is not running". Applies to task pods started after the release.
  # Before that omp 4737651 and claude-code c2fb823:
  # omp 4737651 (main pipeline 9445, ts-test + harness image verify green; MR
  # !19): the omp driver reads GET /models through the sidecar at pod start
  # and writes each granted alias's contextWindow, maxTokens min(65,536, the
  # model's cap) and an exact compaction trigger (window - maxTokens - 24,576).
  # Rogue (routeway/glm-5.3-flash-uncensored, 262,144) had sent 199,817 in +
  # 65,536 out with no window known (2026-11-01). Claude-code stays at c2fb823.
  # Before that omp c2fb823:
  # omp and claude-code c2fb823 (main pipeline 9257, verify stages green:
  # omp 93 tests + jobs/origin smokes, claude-code real-CLI suite): main's omp
  # harness is now omp 18.14.1 with the background-jobs patch and the
  # 65,536-token driver fix, so omp agents may enable sessions.backgroundJobs.
  # Claude-code default sessions hold a native task-notification auto-turn's
  # model call until the next admitted prompt (the idle interrupt alone had
  # started losing that race). Before that omp f7241c6 (harness-1031-ask,
  # stock 18.14.1, no job module) and claude-code a2a43f4 (main pipeline
  # 9184): 1c24a22 plus ask_user and the `daimyo_permission` server name.
  # omp 177e319 (tag harness-1031b, branch harness-omp-18.14.1 on 8a300c3):
  # stock omp 18.14.1 on Bun 1.4.4 (published package, bundled bin, no omp
  # patch); the omp driver asks for 65,536 output tokens per alias instead of
  # omp's 16,384 default, which truncated Gemini Flash on moira/balanced
  # (Cicada lens schema failures, empty writer turns). Built amd64 locally,
  # verify stage 53 tests green. Before that 013a8dd (harness-1031a).
  # Claude-code 1c24a22 (main pipeline 9181): the SDK harness with session
  # background jobs and agent-call delivery, on the checksum-pinned Claude
  # 2.1.123 native patch; job-origin completion turns skip the user-input
  # schema (c151904's image refused them). omp stays
  # on harness-1031b above (main's omp harness is 18.13.0). Before that
  # claude-code and omp 8a300c3 (pipeline 8160): the coding harness images
  # carry pinned, checksum-verified kubectl v1.36.5 (the cluster minor) so a
  # kubernetes grant is usable - the grant hands the agent a kubeconfig for
  # the sidecar's API-server proxy and expects the real client. Before that
  # claude-code 9747dcd (pipeline 7613): image skills through a session plugin;
  # writable user hooks/agents cannot bypass the sidecar permission decision.
  # omp a9eb769: MCP servers without omp's 30 s client timeout (long granted
  # tool calls such as Cicada's ci_exec). workflow-runner remains at 3f04716
  # (pre-spawned session CLI); before
  # that claude-code and omp at c694ac8 (tag release-1014b, pipeline 6918); before that 3b8f263: a hot session keeps one
  # harness CLI process across turns (claude-code stream-json input, omp
  # --mode rpc, resumed natively after a crash), honour harness.models slots,
  # and stream live text deltas, never journaled. The system prompt is read
  # from a file (an agent's `pkill -f <word>` cannot kill its own harness).
  # workflow-runner before that at 82d82a5; it runs script workflows (§11.5) with no
  # per-project Agent CR.
  # claude-code 68db0d2 (main pipeline 17263 build:harness-claude-code and
  # ts-test green): every turn starts with the memory block (the files of each
  # mounted store, MEMORY.md in full when it is new to the conversation, the
  # three newest journal files), a structured answer may name files for its
  # long values, and an answer Claude Code's schema check sends back may be
  # corrected twice before the task fails `schema`. The memory agents run
  # this image too, so `[memory] dreamerImage` is gone. Moves researcher,
  # frontend, trip-planner (personal), d-r2-cc-int (qa) and ivy,
  # ivy-model-allowlist (seven30) from a build of 2026-10-22. Applies to pods
  # started after the release.
  # claude-code 2b155b5 (main pipeline build:harness-claude-code): tool_result
  # events of built-in tools (bash, read, edit, ...) carry their output,
  # bounded to 16 KiB; before, only a 200-character summary. Applies to pods
  # started after the release.
  # 603e7ade (main pipeline 19513): memory blocks show each attachment's
  # instructions (SPEC-0004); includes every harness change on main before it.
  # 8bbc9771 (main pipeline 21076): accept swarm_message, swarm_item and
  # session_alarm job kinds in daimyo-agent-sdk.
  # 6f809e39 (main pipeline 21238 build:harness-claude-code job 77035): emit `msg` on `tool_call` events.
  # 3614c746 (main pipeline 22518): Cicada v2 foundations (MR !44): budgets, command tasks, fences,
  # revocation reconciler, migrations 0092-0096, CRD schema updates. (SDK harness changes)
  # b942a3aff577f13be39de1ee93af6bd69df0e56c (main pipeline 29180, build:harness-claude-code job 110326,
  # succeeded; other jobs in 29180 hit runner errors; b942a3af is an ancestor of passed main ed4aaf4c):
  # bun 1.5.0, npm 11.21.3, cross-spawn >=7.1.2 <8.0.0 guard (CVE-2026-137199), plus SDK updates since
  # 3614c746 (P1c journal ordering/checkpoints rolled in cc491983, agy runner/pipe release support).
  # Pre-merge scan exempted by owner; build provenance recorded instead.
  daimyo_harness_claude_code_image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-claude-code@${local.daimyo_harness_claude_code_digest}"
  # omp b78f555 (MR !22, main pipeline 11821 build:harness-omp): a structured
  # answer that misses its output schema gets one repair turn before the
  # engine fails it with `schema` (Cicada G25: 13 lens tasks in 14 h ended in
  # prose, broken JSON or wrong keys). Before that d561c04 (c1a99586…).
  # claude-code stays at d561c04: it enforces the schema natively.
  # omp 50094d4 (main pipeline 13665 build:harness-omp and ts-test green):
  # omp waits up to 20 s for the granted MCP servers before its first prompt
  # instead of its 250 ms default, and stops as soon as all have settled. The
  # gateway needs about 20 s for orion's roster, so first turns listed a
  # partial `xd://` set (131 of 350+ tools in one session) and called tools
  # that had not mounted. The cap stays under the engine's 30 s job-control
  # timeout, which spans the CLI's startup. A prewarmed pod spends the wait
  # idle; a turn that arrives sooner waits for the rest. Only harness change
  # since b78f555. Applies to pods started after the release. omp-dev is not
  # moved: its image needs an attestation in org personal.
  # omp a44614a (main pipeline 13704 build:harness-omp, whose verify stage
  # runs harness-agents.test.ts): prepare writes the revision's agent
  # definitions to $HOME/.omp/agent/agents/<name>.md, where omp 18.14.1 reads
  # user task agents (a user agent overrides the bundled one of that name).
  # Orion uses it to give `scout` a shell. Only harness change since 50094d4.
  # Applies to pods started after the release; omp-dev is not moved.
  # omp 2849969 (main pipeline 14169 build:harness-omp; its verify stage ran
  # 106 tests plus the job and origin smokes on omp/18.22.2): omp 18.14.1 ->
  # 18.22.2 with the background-jobs patch re-ported, and `eval` (JavaScript
  # cells that can call the agent's tools) offered to every omp agent whose
  # `bash` group is on, decided by the permission hook as a bash call. The
  # driver also declares `reasoning: false` on its models (18.22 otherwise
  # probes them with real chat requests at session start), writes agent
  # definitions to $PI_CODING_AGENT_DIR/agents (where omp reads them since
  # 18.18.8) and keeps subagents on the main thread. A subagent without an
  # output schema now returns its final message instead of calling `yield`.
  # Applies to pods started after the release. omp-dev moved separately
  # (below) once its build was attested.
  # omp 6158622 (main pipeline 14834 build:harness-omp; its smoke checks the
  # change): MCP tools a server marks readOnlyHint: false run one at a time in
  # the order the model wrote them (Orion's parallel click/type batches reached
  # Deskplane reordered), and unknown arguments reach the server instead of
  # being dropped (a `session` typo silently drove the default headless
  # browser). Only harness change since 2849969. Applies to pods started after
  # the release; omp-dev is not moved.
  # omp 419777c (main pipeline 15504 build:harness-omp; its verify stage ran 106
  # tests and the smokes, one of which checks the change): the omp driver
  # declares imageCountBudget 10 on every granted alias and the patched omp
  # evicts images in chunks of 5. omp has no catalog rule for the `daimyo`
  # provider, so it kept 5 images per request and dropped the oldest on every
  # new screenshot: each browser step rewrote the transcript about 20 messages
  # back and the gateway's prompt cache fell back to the system prompt (Orion
  # thread 01M7XZSM, 2026-11-21: 68 of 203 calls cached only 37,888 tokens and
  # re-sent up to 86,000). Only harness change since 6158622. Applies to pods
  # started after the release; omp-dev is not moved.
  # omp 0143d79 (main pipeline 16400 build:harness-omp): every turn starts
  # with a [Your memory: ...] block listing each mounted store's files and
  # when each was last written. The only harness change since 419777c.
  # claude-code, workflow-runner and omp-dev are not moved.
  # omp 68db0d2 (main pipeline 17263 build:harness-omp): the memory block
  # gains MEMORY.md and the journal as above, and file values. Applies to
  # pods started after the release; omp-dev is not moved.
  # omp 2b155b5 (main pipeline build:harness-omp): built-in tool results
  # (eval, bash, read, edit, ...) carry their output, bounded to 16 KiB, as
  # for claude-code above. Applies to pods started after the release; omp-dev
  # is not moved.
  # omp d4a9c73 (pipeline 17571 build:harness-omp): `tool` on PATH, the
  # task's MCP tools from the shell (`tool list|describe|call`, key=@path,
  # --to PATH). omp-dev is not moved: its image needs an attestation.
  # 603e7ade (main pipeline 19513): memory blocks show each attachment's
  # instructions (SPEC-0004); includes every harness change on main before it.
  # 8bbc9771 (main pipeline 21076): accept swarm_message, swarm_item and
  # session_alarm job kinds in daimyo-agent-sdk. omp-dev is not moved.
  # 6f809e39 (main pipeline 21238 build:harness-omp job 77036): emit `msg` on `tool_call` events. omp-dev is not moved.
  # 3614c746 (main pipeline 22518, build:harness-omp job 82779, retried after a flaky
  # prewarm test race): SDK harness changes from Cicada v2 foundations (MR !44).
  # bdfa92ea removes the kubectl checksum from /tmp.
  daimyo_harness_omp_image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-omp@${local.daimyo_harness_omp_digest}"
  # strands 18b774bf (main pipeline 19269 build:harness-strands; verify stage ran
  # 13/13 tests on Bun + @strands-agents/harness@0.6.0 + @strands-agents/sdk@1.27.0):
  # parallel MCP discovery with listMaxPages=256, bounded direct MCP tool budget
  # (prioritizing daimyo) with large/overflow servers routed on-demand through
  # mcp__daimyo__search_tools + mcp__daimyo__call_tool (preserving sidecar
  # policies/approvals, $file/$out, images, and readOnlyHint:false FIFO writes),
  # plus Monty Python programmatic_tool_caller, sanitized MCP tool names, chunked
  # image eviction, systemPromptMode: replace, timezone, AgentSkills, SessionManager,
  # DAIMYO_PERMISSION_URL intervention, and daimyo/jobs handshake.
  # 603e7ade (main pipeline 19513): memory blocks show each attachment's
  # instructions (SPEC-0004); includes every harness change on main before it.
  # 47271636 (main pipeline 19687 build:harness-strands; verify stage ran 18/18
  # tests): structural <untrusted_tool_result> fencing + automatic RFC-3339
  # timestamp localization in the harness timezone + DAIMYO_SKILLS_DIR env.
  # 8c0c9e09 (main pipeline 19916 build:harness-strands; verify stage ran 24/24
  # tests): 1568 px WebP image normalization (512 KiB lossless passthrough,
  # EXIF orientation, WeakMap memoization) across tool results and model calls.
  # fecfbbf5 (main pipeline 20256 build:harness-strands; verify stage ran 25/25
  # tests): classify mid-stream LiteLLM socket timeouts and late content_filter
  # aborts as ModelNetworkError so DefaultModelRetryStrategy retries cleanly.
  # 8bbc9771 (main pipeline 21076): accept swarm_message, swarm_item and
  # session_alarm job kinds in daimyo-agent-sdk.
  # strands + workflow-runner: 3614c746 (main pipeline 22518): Cicada v2 foundations (MR !44): budgets, command tasks, fences,
  # revocation reconciler, migrations 0092-0096, CRD schema updates.
  # 3d1a9436 updates Strands for model continuation.
  # strands ed4aaf4cba29518c67c162ced4449ecc7daad46a (main pipeline 29495, build:harness-strands; job ID unreadable):
  # bun 1.5.0, @strands-agents/harness 0.8.0, @strands-agents/sdk 1.29.0, cross-spawn ^7.1.2 override and guard (CVE-2026-137199).
  # workflow-runner ed4aaf4cba29518c67c162ced4449ecc7daad46a (main pipeline 29495, build:workflow-runner; job ID unreadable):
  # bun 1.5.0, perl-base >= 5.40.1-6+deb13u1 guard (CVE-2026-13221, CVE-2026-42496, CVE-2026-8376), plus SDK updates since 3614c746.
  # Pre-merge scans exempted by owner; build provenance recorded instead.
  daimyo_harness_strands_image         = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-strands@${local.daimyo_harness_strands_digest}"
  daimyo_harness_workflow_runner_image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-workflow-runner@${local.daimyo_harness_workflow_runner_digest}"
  # omp-dev 2849969 (main pipeline 14169 build:harness-omp-dev): the dev
  # toolchains layered on the omp harness above, so `dev` gets omp 18.22.2,
  # `eval` and the harness changes main has made since 177e319 (the omp notes
  # above). Attested v1 in org personal by the kit itself, run on a laptop
  # with the docker runtime: `daimyoctl conformance <image> --agent <dev CR>
  # --runtime docker --sample-input 'chat={"prompt":"…"}' --attest --org
  # personal`, with TMPDIR under $HOME so colima can mount the kit's files.
  # 7 checks passed; `events` and `cancel` were skipped (the kit's fake model
  # cannot hold a harness turn open). Before that 177e319 (tag harness-1031b,
  # stock omp 18.14.1), attested by hand (01M68NEQWDYYD1YNFBX9M71P5G).
  # 3614c746 (main pipeline 22518, build:harness-omp-dev job 82489): rebuilt on the new
  # omp harness (SDK harness changes from Cicada v2 foundations, MR !44).
  # bdfa92ea disables the npm smoke check compile cache.
  daimyo_harness_omp_dev_image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-omp-dev@${local.daimyo_harness_omp_dev_digest}"
  # agy 93ee10ee (main pipeline 28779 build:harness-agy job 108894): unmodified
  # Google Antigravity CLI driving stream-json headless, with schemaInPrompt=false
  # + schemaRepair=true so output schemas are passed only via --json-schema. A
  # silent output stream is stopped and resumed once, then fails the turn.
  # 43e81c72 (main pipeline 28993, build:harness-agy job 109639): a warm agy is
  # restarted, in the same conversation, when a turn's output schema changes.
  # ed4aaf4cba29518c67c162ced4449ecc7daad46a (main pipeline 29495, build:harness-agy; job ID unreadable):
  # npm 11.21.3 and cross-spawn >=7.1.2 <8.0.0 guard (CVE-2026-137199); no sdk/typescript changes since 43e81c72.
  # Pre-merge scan exempted by owner; build provenance recorded instead.
  daimyo_harness_agy_image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-harness-agy@${local.daimyo_harness_agy_digest}"
  # d7e6ec1 echo (pipeline 6422): org personal's echo, attested there.
  daimyo_echo_image = "registry.gitlab.home.shdr.ch/so/daimyo/echo-agent@${local.daimyo_echo_digest}"
  # 7eaeb9c echo (pipeline 6741, current Python SDK: prompt cancel, no null
  # data part): org qa's echo, attested in qa by the campaign client.
  daimyo_qa_echo_image = "registry.gitlab.home.shdr.ch/so/daimyo/echo-agent@${local.daimyo_qa_echo_digest}"
  # dev-sandbox be26e7f0 (so/dev-sandbox pipeline 19268): NixOS 25.11 personal
  # dev sandbox image (uid 10001, single-user local Nix with preloaded store DB
  # and cluster ncps + Attic binary caches).
  daimyo_dev_sandbox_image = "registry.gitlab.home.shdr.ch/so/dev-sandbox/sandbox@${local.daimyo_dev_sandbox_digest}"
  daimyo_ns                = local.namespaces["daimyo-system"]
  daimyo_host              = "daimyo.home.shdr.ch"
  daimyo_registry_host     = "registry.gitlab.home.shdr.ch"
  daimyo_labels            = { app = "daimyo" }
  # The controller reconciles only CRs carrying its instance label
  # (config.controller.instance below); unlabelled CRs are ignored.
  daimyo_instance  = "daimyo"
  daimyo_cr_labels = merge(local.daimyo_labels, { "daimyo.shdr.ch/instance" = local.daimyo_instance })
  # Org `qa` is the venue of the end-to-end test campaign (daimyo repo
  # docs/plans/2026-10-10-e2e-campaign.md); its objects carry this label too.
  daimyo_qa_labels = merge(local.daimyo_cr_labels, { "daimyo.shdr.ch/campaign" = "e2e" })
  # Model alias the bootstrap echo agent's grant names. Must exist in
  # aether's LiteLLM config (litellm_config.yaml.tftpl): a cheap real alias
  # so key minting succeeds even though echo never calls the model.
  daimyo_echo_model = "moira/flash"
  # Orgs are owners (the operator, Seven30); tools such as Cicada and Orion
  # act inside them as Service principals.
  daimyo_orgs = toset(["personal", "seven30", "qa"])
  # Orgs whose model keys daimyo mints in the LiteLLM team of the same name
  # (Org spec.litellm.team): the team's model list bounds what they reach,
  # and Moira routes their tier requests inside it (litellm_hooks.py
  # _team_bound). Teams: register_litellm_virtual_keys.yml litellm_teams.
  daimyo_litellm_team_orgs = ["seven30"]
  # Orgs Cicada works in: their issuers admit svc:cicada and the automation
  # client, svc:cicada gets daimyo_cicada_policy there, and their task pods
  # reach Cicada's MCP and its build hosts.
  daimyo_cicada_orgs = ["personal", "seven30"]
  # Cicada's machine principals, as issuer entries every Cicada org trusts.
  daimyo_cicada_issuers = [
    for azp in ["cicada", "cicada-automation"] : {
      issuer         = "https://auth.shdr.ch/realms/aether"
      audiences      = ["daimyo"]
      principal      = { claim = "azp", prefix = "svc:" }
      requiredClaims = { azp = azp }
    }
  ]
  # Orgs whose tasks reach Deskplane's REST API, MCP server and workload
  # tunnel (daimyo_tasks_egress and deskplane_mcp_daimyo_ingress).
  daimyo_deskplane_orgs = ["personal", "qa", "seven30"]
  # Orgs whose tasks reach pop's MCP server through the Caddy front
  # (daimyo_tasks_egress); pop trusts their task tokens (pop.tf agent_issuers).
  daimyo_pop_orgs    = ["personal"]
  daimyo_s3_endpoint = "https://s3.seaweed.home.shdr.ch"
  # Hostnames Daimyo task pods may resolve and reach over HTTPS
  # (daimyo_tasks_egress): the toFQDNs allowlist and the DNS allowlist are
  # both built from this, so a name is resolvable exactly when it is
  # reachable and anything else fails at once with a DNS refusal instead of
  # a connect timeout.
  daimyo_tasks_fqdns_common = [
    "gitlab.home.shdr.ch",
    "registry.gitlab.home.shdr.ch",
    "registry.npmjs.org",
    "registry.yarnpkg.com",
    "pypi.org",
    "files.pythonhosted.org",
    "s3.seaweed.home.shdr.ch",
  ]
  # Cicada's writers (dev-box Kata pods with static Nix) and ci_exec sandboxes
  # build the repositories Cicada runs (cicada.tf): crates, Go modules, Nix
  # flakes/substituters (falling back to cache.nixos.org / cachix on ncps miss)
  # and pinned tool downloads.
  daimyo_cicada_build_fqdns = [
    "index.crates.io",
    "static.crates.io",
    "crates.io",
    "static.rust-lang.org",
    "github.com",
    "api.github.com",
    "codeload.github.com",
    "objects.githubusercontent.com",
    "raw.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "proxy.golang.org",
    "sum.golang.org",
    "storage.googleapis.com",
    "www.sqlite.org",
    "cache.nixos.org",
    "channels.nixos.org",
    "releases.nixos.org",
    "tarballs.nixos.org",
    "nix-community.cachix.org",
  ]
  # The dev agent's toolchains (the omp-dev harness image) fetch crates, Rust
  # toolchains and GitHub releases from its task pods; npm and pypi come from
  # the common allowlist. Named once so the DNS and HTTPS rules agree.
  daimyo_personal_build_fqdns = [
    "crates.io",
    "index.crates.io",
    "static.crates.io",
    "static.rust-lang.org",
    "github.com",
    "api.github.com",
    "codeload.github.com",
    "objects.githubusercontent.com",
    "raw.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "cache.nixos.org",
    "channels.nixos.org",
    "releases.nixos.org",
    "tarballs.nixos.org",
    "nix-community.cachix.org",
    "nix-cache.home.shdr.ch",
    "attic.home.shdr.ch",
  ]
  # Polymarket's public read-only market-data APIs (gamma-api: events and
  # markets; clob: price history), called by the Orion `polymarket` skill from
  # personal task pods. Named once so the DNS and HTTPS rules agree.
  daimyo_personal_polymarket_fqdns = [
    "gamma-api.polymarket.com",
    "clob.polymarket.com",
  ]
  # YouTube's watch page, Innertube player API and timedtext captions, all on
  # www.youtube.com, called by the Orion `youtube-content` skill from personal
  # task pods to read video transcripts.
  daimyo_personal_youtube_fqdns = [
    "www.youtube.com",
  ]
  # Google Antigravity CLI endpoints (operator-only orgs: personal + seven30;
  # operator is the sole developer in both orgs).
  daimyo_agy_orgs = ["personal", "seven30"]
  daimyo_personal_agy_fqdns = [
    "daily-cloudcode-pa.googleapis.com",
    "cloudcode-pa.googleapis.com",
    "oauth2.googleapis.com",
    "accounts.google.com",
    "www.googleapis.com",
  ]
  daimyo_tasks_fqdns = {
    for org in local.daimyo_orgs : org => distinct(concat(
      local.daimyo_tasks_fqdns_common,
      contains(local.daimyo_deskplane_orgs, org) ? [local.deskplane_host] : [],
      contains(local.daimyo_pop_orgs, org) ? ["pop.home.shdr.ch"] : [],
      contains(local.trip_planner_orgs, org) ? local.trip_planner_public_mcp_hosts : [],
      contains(local.daimyo_cicada_orgs, org) ? local.daimyo_cicada_build_fqdns : [],
      org == "personal" ? local.daimyo_personal_build_fqdns : [],
      org == "personal" ? local.daimyo_personal_polymarket_fqdns : [],
      org == "personal" ? local.daimyo_personal_youtube_fqdns : [],
      contains(local.daimyo_agy_orgs, org) ? local.daimyo_personal_agy_fqdns : [],
      org == "seven30" ? ["meridian.mars.seven30.xyz", "pop.home.shdr.ch", "s3.home.shdr.ch"] : [],
    ))
  }
  daimyo_s3_region = "us-east-1"
  # Static in-cluster service names (not resource references): referencing
  # live resources pulls their dependency chains into every targeted plan.
  daimyo_litellm_upstream = "http://litellm.litellm.svc.cluster.local:4000"
  daimyo_svc_name         = "daimyo-api"
  # Inquest v2/v3 webhook ingress on org `personal` retired at Cicada v2
  # cutover (§16.4): removes `signal-grafana`, `signal-turmeric`, and
  # `signal-metatron` webhook endpoints from `Org/personal` so no alert can
  # trigger `Workflow/inquest-triage`. Historical runs and `inquest-kb` remain
  # intact in `daimyo-pg`.
  inquest_v2_daimyo_webhooks = false
}

# --- Chart release SHA precondition ------------------------------------------------
resource "terraform_data" "daimyo_chart_present" {
  lifecycle {
    precondition {
      condition     = can(regex("^[0-9a-f]{40}$", local.daimyo_chart_release))
      error_message = "daimyo_chart_release must be a 40-char commit SHA published by so/daimyo chart-publish CI."
    }
  }
}

# --- Registry pull secret (server/migrate pods + task pods) -----------------------

resource "kubernetes_secret_v1" "daimyo_registry" {

  metadata {
    name      = "daimyo-gitlab-registry"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.daimyo_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# Each tasks namespace needs its own copy: task pods reference it by name and
# cross-namespace secret references do not exist.
resource "kubernetes_secret_v1" "daimyo_tasks_registry" {
  for_each = local.daimyo_orgs

  metadata {
    name      = "daimyo-gitlab-registry"
    namespace = "${each.key}-tasks"
    labels    = local.daimyo_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.daimyo_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

# --- Credential Secrets (chart `secrets.*` + `secretFiles.*`) ---------------------
# The chart never creates credential Secrets; it mounts these read-only into
# the server/migrate pods (see _dbinit.tpl). CNPG `managed.roles` generates
# the api/engine passwords into the Secrets below at Cluster bootstrap.

resource "random_password" "daimyo_postgres_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "daimyo_postgres" {

  metadata {
    name      = "daimyo-postgres"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    password = random_password.daimyo_postgres_password.result
  }
}

resource "kubernetes_secret_v1" "daimyo_postgres_api" {

  metadata {
    name      = "daimyo-postgres-api"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    # CNPG managed.roles reads the role's login from this Secret: `username`
    # must name the role. The password is a placeholder CNPG overwrites.
    username = "daimyo_api"
    password = random_password.daimyo_postgres_password.result
  }

  lifecycle {
    ignore_changes = [data]
  }
}

resource "kubernetes_secret_v1" "daimyo_postgres_engine" {

  metadata {
    name      = "daimyo-postgres-engine"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    # CNPG managed.roles reads the role's login from this Secret: `username`
    # must name the role. The password is a placeholder CNPG overwrites.
    username = "daimyo_engine"
    password = random_password.daimyo_postgres_password.result
  }

  lifecycle {
    ignore_changes = [data]
  }
}

resource "kubernetes_secret_v1" "daimyo_litellm" {

  metadata {
    name      = "daimyo-litellm"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    admin-key = local.secrets["litellm.master_key"]
  }
}

# OpenBao token for the Transit signer + KV secrets reader: a periodic token
# with the daimyo-server policy (openbao_daimyo.tf), stored here, never in
# values. Mint it as an ORPHAN (`auth/token/create-orphan`, period 768h): a
# child of the deploy credential is revoked when that 12h credential expires
# (2026-10-10 outage). The chart's render-config init container copies the
# token at pod start, so after `kubectl patch secret daimyo-openbao` run
# `kubectl rollout restart deploy/daimyo-server`. To be replaced by the
# Kubernetes auth role below once the server supports it.
resource "kubernetes_secret_v1" "daimyo_openbao" {

  metadata {
    name      = "daimyo-openbao"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    # Placeholder replaced by the operator-minted periodic token (stage 2).
    token = "placeholder-rotate-me"
  }

  lifecycle {
    ignore_changes = [data]
  }
}

# S3 identity for archives/artifacts/audit + CNPG barman backup. Scoped like
# the siren identity in db_backups.tf (buckets + /*), pushed with
# `task seaweedfs:s3-identities:deploy` after apply.
resource "random_password" "daimyo_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "daimyo_s3_secret_key" {
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "daimyo_s3" {

  metadata {
    name      = "daimyo-s3"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  type = "Opaque"
  data = {
    AWS_ACCESS_KEY_ID     = random_password.daimyo_s3_access_key.result
    AWS_SECRET_ACCESS_KEY = random_password.daimyo_s3_secret_key.result
    AWS_DEFAULT_REGION    = local.daimyo_s3_region
  }
}

resource "terraform_data" "daimyo_buckets" {
  depends_on = [random_password.daimyo_s3_access_key, random_password.daimyo_s3_secret_key]

  triggers_replace = ["daimyo-personal,daimyo-seven30,daimyo-qa,daimyo-cicada,daimyo-backups"]

  provisioner "local-exec" {
    command = <<-EOT
      for bucket in $S3_BUCKETS; do
        aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || \
          aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$bucket" >/dev/null
      done
    EOT
    environment = {
      AWS_ACCESS_KEY_ID         = local.secrets["seaweedfs.s3_admin_access_key"]
      AWS_SECRET_ACCESS_KEY     = local.secrets["seaweedfs.s3_admin_secret_key"]
      AWS_DEFAULT_REGION        = "us-east-1"
      AWS_EC2_METADATA_DISABLED = "true"
      S3_ENDPOINT               = local.daimyo_s3_endpoint
      S3_BUCKETS                = "daimyo-personal daimyo-seven30 daimyo-qa daimyo-cicada daimyo-backups"
    }
  }
}

# --- Helm release + CRDs (from pinned so/daimyo OCI chart & GitLab raw SHA) --------
# Helm installs CRDs only on release creation; manage the CRD schemas separately
# from the exact immutable commit SHA so upgrades apply schema changes cleanly
# without requiring a local sibling checkout.

data "http" "daimyo_crd" {
  for_each = toset([
    "daimyo-agents.yaml",
    "daimyo-sandboxclasses.yaml",
    "daimyo-schedules.yaml",
    "daimyo-orgs.yaml",
    "daimyo-workflows.yaml",
    "daimyo-configbundles.yaml",
  ])

  url = "https://gitlab.home.shdr.ch/api/v4/projects/so%2Fdaimyo/repository/files/deploy%2Fhelm%2Fdaimyo%2Fcrds%2F${each.key}/raw?ref=${local.daimyo_crd_release}"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Failed to fetch Daimyo CRD ${each.key} at ref ${local.daimyo_crd_release} (HTTP ${self.status_code})."
    }
  }
}

resource "kubectl_manifest" "daimyo_agent_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-agents.yaml"].response_body
  server_side_apply = true
}

# The SandboxClass schema likewise: daimyo 8ecf6f4 adds `imageRepository`
# (exactly one of image/imageRepository, CEL-validated).
resource "kubectl_manifest" "daimyo_sandboxclass_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-sandboxclasses.yaml"].response_body
  server_side_apply = true
  force_conflicts   = true
}

# The standalone Schedule schema (daimyo standalone-schedules, migration 0049):
# a schedule that targets an existing agent operation, API- or GitOps-managed.
# The isolated release gate installed it first, so take ownership with
# server-side apply.
resource "kubectl_manifest" "daimyo_schedule_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-schedules.yaml"].response_body
  server_side_apply = true
  force_conflicts   = true
}

# The Org schema: daimyo 88dc876 adds `tokenExchange` (the audiences a
# workload token may be exchanged between at the org's token endpoint). The
# chart installed it at release creation, so take ownership with server-side
# apply.
resource "kubectl_manifest" "daimyo_org_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-orgs.yaml"].response_body
  server_side_apply = true
  force_conflicts   = true
}

# The Workflow schema: daimyo memory stores (SPEC-0004) add `memory` to an
# `agent` step and to a workflow's schedules. Installed by the chart and
# hand-applied since, so take ownership with server-side apply.
resource "kubectl_manifest" "daimyo_workflow_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-workflows.yaml"].response_body
  server_side_apply = true
  force_conflicts   = true
}

# The ConfigBundle schema: daimyo a428b076 adds `storage` ({key, sha256, skills},
# exactly one of contents/storage CEL-validated) so large multi-version skill
# bundles stay authoritative in Kubernetes without hitting etcd's 1.5 MiB limit.
resource "kubectl_manifest" "daimyo_configbundle_crd" {
  depends_on = [terraform_data.daimyo_chart_present]

  yaml_body         = data.http.daimyo_crd["daimyo-configbundles.yaml"].response_body
  server_side_apply = true
  force_conflicts   = true
}

# Molecule runner pool (daimyo docs/ops/molecule-runners.md): `harness.kind:
# molecule` agents run as wasm components in daimyo-molecule runners, not Kata
# pods, for Orion's orion-molecule test agent. The runner is 5edd331: Claude
# Code tool names on the wire (Read/Write/Edit/TodoWrite, meta-tools
# mcp__daimyo__search_tools/call_tool); f171c95's mcp_search/mcp_call made
# Anthropic bill claude-bridge traffic as third-party extra usage, and the
# bridge failed closed. f171c95: MCP tools on demand (the model no longer gets
# all 488 granted tool schemas, ~190K tokens, with every call). Built on
# Coder with cargo
# zigbuild (glibc 2.36) and appended as one layer onto the c8b2f5c image
# (main pipeline 9451, build:daimyo-molecule), so the components and their
# pin are c8b2f5c's. c8b2f5c: MCP tool lists shared across the runner's
# sessions (same org/project/agent, 10 min stale-while-revalidate), no
# standing MCP notification streams, and a session's MCP client released
# after 60 s unused (its gateway session ends with a DELETE). The engine side
# is unchanged since 19ae53c, so it runs against any server from there on.
# The component pin is that image's
# /opt/molecule/components/agents/molecule-agent.sha256. Bump both together.
# Before that 0911756 (pipeline 9329; per-session tool cache), and 19ae53c
# (pipeline 9215; serial MCP listing, ~10-47 s per turn).
locals {
  # 3517217 (main pipeline 17865): an agent granted at most 24 MCP tools gets
  # them directly, with their schemas (Orion's tutor). Same component pin.
  # f3fb2c5e (main pipeline 19266): MCP allowlist uses glob_matches so wildcard
  # grants such as trailing `*` rules pass through. Same cached component pin.
  # 474dd2b9 (main pipeline 19650 build:daimyo-molecule): structural
  # <untrusted_tool_result> fencing + automatic RFC-3339 timestamp localization
  # in the harness timezone + DAIMYO_SKILLS_DIR env. Component pin verified from
  # daimyo-molecule-0 startup log (0ba343c7).
  # 385a7283 (main pipeline 19856 build:daimyo-molecule job 70983, molecule pin
  # 104ae4f): WASI preopen extra-root discovery (`Workspace::from_preopens` +
  # `MUTATE_DIRECTORY`), multimodal image `read_file` with magic-byte
  # verification (PNG/JPEG/GIF/WebP), Code Mode runtime globals doc, and
  # `startupProbe` on the Molecule StatefulSet.
  # 476df47c (main pipeline 19911 build:daimyo-molecule job 71421, molecule pin
  # b871c6f): allow WASI command and session-job `cwd` inside configured
  # `extra_mounts` (e.g. `/memory/...`, `/mnt/...`) and `/skills` (read-only),
  # preserving RO/RW permissions and `cap-primitives` symlink confinement.
  # Component pin unchanged (`1d33033b`, verified via `crane export`).
  # 8c0c9e09 (main pipeline 19916 build:daimyo-molecule job 71463, molecule pin
  # 61756b38): content-addressed image blobs under `/work/.molecule/blobs/<sha256>`
  # (keeping SessionState free of raw base64), native host 1568 px WebP
  # downscaling (512 KiB lossless passthrough, EXIF orientation), MCP tool image
  # externalization, legacy inline SessionState migration on load, and compact
  # MCP ImageRef preview resolution. Component pin updated to `2a782190`
  # (verified via `crane export`); retired sessions fall back cleanly via
  # daimyo-server's retired-component fallback.
  # b4a307e0 (main pipeline 20032 build:daimyo-molecule): generalized model
  # proxy with spec.harness.fallbackModels cooldown failover (never failing
  # over on BudgetExceededError). Same cached molecule-agent component pin.
  # aad28d0a (main pipeline 20090 build:daimyo-molecule): bundles
  # everystate.wasm v0.4.5-marrow.1 in /opt/molecule/components, stages
  # /work/.daimyo/input.json per turn, and allows declared spec.calls
  # (server == "agents") when decide_mcp falls through to default:mcp-ask.
  # Same cached molecule-agent component pin.
  # 7fd91b17 (main pipeline 20228 build:daimyo-molecule): an `ask` call that
  # cannot be parked for approval is refused with the real reason. Same
  # cached molecule-agent component pin.
  # 2b59daf2 (main pipeline 20253 build:daimyo-molecule job 73257, molecule pin
  # 28f1812c): skip already-stubbed observations in stub_before_index (stops
  # elided-<call_id>.txt data loss), stub up to recent_turns_floor under
  # Pressure::Stub for prompt-cache stability, and skip no-op stub_passes
  # increments. Component pin updated to `828ff48c` (verified from image).
  # aedbaaf0 (main pipeline 20304, molecule pin 58b5daf): standardized runtime.
  # c7735553 (main pipeline 21026 build:daimyo-molecule job 76154): SPEC-0005 swarm & alarm
  # host bindings in the molecule runner; molecule-agent component pin unchanged (`8415dd79`,
  # verified from image layer).
  # 22737b9f (main pipeline 21128 build:daimyo-molecule job 76606): Molecule hardening &
  # warm cache (persistent ceph-rbd `.cache/` workspace/memory cache, Slot::{Preparing,
  # Active, Retiring}, durable host JobReporter, full host-FS confinement, SIGTERM drain,
  # runner-wide 429 retry + scoped model cooldowns, OTel spans + private :9090/metrics,
  # precompiled `.cwasm` stage). Component pin unchanged (`8415dd79`, verified in job 76606).
  # d4bd34e1 (main pipeline 21178 build:daimyo-molecule job 76790, molecule pin 4eed94ae):
  # upstream so/molecule hardening (single-use policy_hook permits in tools/call, SSRF-pooled
  # .no_proxy() HTTP, SSE terminal framing, 10%-hysteresis Pressure::Stub, transactional
  # overflow #2, 4k summary + ReadLedger persistence, post-loop answer_repair_attempts,
  # Component::deserialize_file mmap with 0644 .cwasm permissions, runner+workload
  # SharedMemoryBudget, zero-FS host timeout, MCP pooling/per-server locks/no transient
  # cache eviction, Code Mode /skills, bash streaming/flags, independent shell_enabled).
  # Component pin updated to `7aa2af49` (verified in job 76790 precompile log).
  # 05c0ff49 (main pipeline 21215 build:daimyo-molecule job 76941, molecule pin 674205b7):
  # ephemeral per-call elapsed/turn resource meter (`[elapsed: Xs / Ys | turn: N/M]`)
  # appended at wire tail only (never persisted in SessionState.history, skipped on
  # schema-repair turns and unbounded deadlines). Component pin updated to `1d3325e1`
  # (verified in job 76941 precompile log).
  # 832f768b (main pipeline 21223 build:daimyo-molecule job 76970, molecule pin 38fe927f):
  # OpenCode-derived prompt caching + wire hardening across molecule and daimyo-molecule
  # (wrap-up tool preservation + tool_choice:none, deterministic tool sorting, on-prefix
  # compaction, 2-block system split, typed 429 vs overflow errors, byte-safe Vec<u8> SSE
  # framing, missing tool_call.index + nameless call settlement, multi-provider cached token
  # usage, 402->Throttled, primary-only reasoning_content replay, 64-char prompt_cache_key
  # clamp + x-session-affinity, and fork/parent cache_affinity). Component pin updated to
  # `37ed1304` (verified in job 76970 precompile log).
  # 6f809e39 (main pipeline 21238 build:daimyo-molecule job 77032, molecule pin ffcb204f):
  # emit real LiteLLM response/request IDs on TextDelta/Reasoning/Text/ToolCall (fallback
  # x-litellm-call-id -> synthetic model-{n}) plus modern MCP 2026-07-28 client lifecycle
  # (ClientLifecycleMode::Auto with 2025-11-25 fallback and version-gated mcp_skills).
  # Component pin unchanged at `37ed1304` (verified in job 77032 precompile log).
  # 6d1cc667 (main pipeline 21354 build:daimyo-molecule job 77383, molecule pin ffcb204f):
  # extract fenced/prose structured JSON in `result_of` / `validate_structured_answer`
  # (matching `molecule::react::extract_answer_json`) and sanitize direct MCP/agent wire
  # tool names to `^[a-zA-Z0-9_-]{1,64}$` with lossless reverse mapping in `model.rs`.
  # Component pin unchanged at `37ed1304` (verified in job 77383 precompile log).
  # d152ae9b (main pipeline 21508 build:daimyo-molecule #78090 green, molecule pin ffcb204f):
  # expose built-in `mcp__daimyo__sandbox_{create,exec,read_file,write_file,delete}` meta-tools
  # when `GrantsFile.sandboxes` is non-empty (WS-9 #2; Orchestration class, fenced via result_enrich,
  # dedicated non-60s sandbox HTTP client for long-lived SSE exec streams).
  # Component pin unchanged at `37ed1304` (verified in job 78090 precompile log).
  # 3614c746 (main pipeline 22518): Cicada v2 foundations (MR !44): budgets, command tasks, fences,
  # revocation reconciler, migrations 0092-0096, CRD schema updates. Component pin unchanged at `37ed1304`
  # (verified in pipeline 22518 build:daimyo-molecule precompile log).
  # beccef83 (main pipeline 24830 build:daimyo-molecule #94491 green, molecule pin 0b8a6fc8):
  # bound synchronous MCP tools/list cache misses with MCP_LIST_TIMEOUT (10s) and evict/cancel
  # stuck clients on timeout so one dead MCP server (e.g. pop during a node reboot) cannot stall
  # search_tools for 5 minutes. Component pin updated to `ffa8ff9b` (verified in job 94491 precompile log).
  # 6c8742c2 (main pipeline 25805, build:daimyo-molecule job 97772): P0/P1a/P1b
  # (daimyo-kernel, store/lease/sandbox support). Component pin unchanged at `ffa8ff9b`.
  # 0e1bbb4c (main pipeline 26026, build:daimyo-molecule job 98668).
  # Component pin updated to `d351a9a9` (verified in job 98668 precompile log).
  # adfc9da3 (main pipeline 26521, build:daimyo-molecule job 100708): RemoteWorkspace adapter
  # for swarm sandboxes. Component pin updated to `0b1e4b34` (verified in job 100708 precompile log).
  # 3d1a9436 pairs the runner with the agent compiled in job 101181.
  # ee728b14 (job 102210) includes MCP connection retries with the same agent digest.
  # 4d0d9284 (main pipeline 27580, build:daimyo-molecule job 105128, molecule pin bb5364f):
  # MCP server instructions, canonical typed discovery, concurrent Promise.all Code Mode,
  # local arg validation, capabilities_snapshot artifact, and immutable prefix-bound thinking.
  # 003fa7ee (main pipeline 27590, build:daimyo-molecule job 105178, molecule pin 345c9b4):
  # deduplicates identical MCP server instructions across multiple server aliases
  # (e.g. Meridian grants) alongside MCP v2, concurrent Code Mode, and prefix-bound thinking.
  # 828b3e15 (main pipeline 27705, build:daimyo-molecule job 105671, molecule pin 0e73af53):
  # @cloudflare/codemode-derived optimizations — water-filling structural JSON truncation
  # paired with lossless offload, acorn AST eval normalization, compact returns (>1 KB),
  # lightweight ranked tools.search(), dot-notation tools.describe(), and budget spec.
  # f28aa9ce (main pipeline 27807, build:daimyo-molecule job 105984, molecule pin ad814afe):
  # peel <untrusted_tool_result> fence before structural JSON truncation so external MCP and
  # code_mode JSON responses shrink structurally instead of falling back to head/tail slicing.
  # 3b63c50d (main pipeline 28651, build:daimyo-molecule job 108588, molecule pin 7715bd7e):
  # upgrade local search_tools to BM25F and delegate to generic MCP
  # io.modelcontextprotocol/tools-search (`tools/search`) with RRF fusion, strict local
  # grant intersection, and automatic BM25F fallback. Same cached molecule-agent component pin.
  # fd80464f (main pipeline 32632, build:daimyo-molecule 122997, molecule pin 43818cad):
  # molecule!68-!71 (K=2 skill routing, compaction recovery, progress nudge, lossless sandbox)
  # + !148 (SkillRouter timeout headroom) + verified molecule-agent.sha256 from image.
  # Driven from config/daimyo-molecule-artifact.json (copied verbatim from
  # so/daimyo molecule-artifact job 139461, main pipeline 36034, 70a23bc9).
  daimyo_molecule_artifact        = jsondecode(file("${path.module}/../../config/daimyo-molecule-artifact.json"))
  daimyo_molecule_tag             = local.daimyo_molecule_artifact.image_digest
  daimyo_molecule_agent_component = local.daimyo_molecule_artifact.agent_component
}

# Read-only NFS volume over the Anna's Archive download directory for the
# `daimyo-molecule` runner pool (`daimyo-system`). Mirrors
# `daimyo_personal_annas_downloads` in `litellm.tf` so `orion` (running on
# `harness.kind: molecule`) can resolve its read-only `annas-downloads` mount
# at `/mnt/annas` through Molecule's fail-closed `[[mounts]]` allowlist.
resource "kubernetes_persistent_volume_v1" "daimyo_molecule_annas_downloads" {
  metadata {
    name = "daimyo-system-annas-downloads"
  }

  spec {
    capacity = { storage = "50Gi" }

    access_modes                     = ["ReadOnlyMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = "nfs-hdd"

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "daimyo-system-annas-downloads"
        read_only     = true
        volume_attributes = {
          server = local.nfs_server_ip
          # Static share path of litellm/annas-downloads (not a live resource
          # reference, so targeted plans on daimyo don't pull in csi_driver_nfs).
          share = "/mnt/hdd/data/pvc-7d5a57d0-80e7-4627-8e68-16ee4741e185"
        }
      }
    }

    mount_options = ["nfsvers=4.1", "hard", "nointr", "ro"]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "daimyo_molecule_annas_downloads" {

  metadata {
    name      = "annas-downloads"
    namespace = local.daimyo_ns
  }

  spec {
    access_modes       = ["ReadOnlyMany"]
    storage_class_name = "nfs-hdd"
    volume_name        = kubernetes_persistent_volume_v1.daimyo_molecule_annas_downloads.metadata[0].name

    resources {
      requests = { storage = "50Gi" }
    }
  }
}

# --- Shared aether-nats mTLS identities (zero static NATS credentials) -------
# Each Daimyo account (`DAIMYO` default + per-org `personal`/`seven30`/`qa`)
# authenticates to `aether-nats` (`events` namespace) with its own auto-rotated
# 24h `step-ca` client certificate carrying a distinct SPIFFE URI SAN mapped by
# NATS `verify_and_map: true`.

locals {
  daimyo_nats_client_identities = merge(
    {
      default = local.events_nats_daimyo_default_uri
    },
    {
      for org, uri in local.events_nats_daimyo_org_uris : "org-${org}" => uri
    },
  )
}

resource "kubernetes_config_map_v1" "daimyo_step_ca_root" {

  metadata {
    name      = "step-ca-root"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "daimyo_step_ca_provisioner" {

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.daimyo_ns
    labels    = local.daimyo_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "daimyo_step_issuer" {
  depends_on = [
    kubernetes_secret_v1.daimyo_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.daimyo_ns
      labels    = local.daimyo_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.daimyo_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.daimyo_ns
        }
      }
    }
  })
}

resource "kubectl_manifest" "daimyo_nats_client_certs" {
  for_each   = local.daimyo_nats_client_identities
  depends_on = [kubectl_manifest.daimyo_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "daimyo-nats-${each.key}-tls"
      namespace = local.daimyo_ns
      labels    = local.daimyo_labels
    }
    spec = {
      secretName  = "daimyo-nats-${each.key}-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "daimyo-nats-${each.key}"
      uris       = [each.value]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Per-table size of the daimyo database, to show what fills the daimyo-pg disks:
# cnpg_daimyo_relation_size_total_bytes{schemaname,relname}, at most 20 series
# per pod. Partitions count under their root; TOAST and indexes with their table.
# The exporter runs this inside the scrape with no lock_timeout, so a table that
# has (or waits for) an ACCESS EXCLUSIVE lock is left out: waiting behind a
# migration would also hold back the default metrics.
resource "kubernetes_config_map_v1" "daimyo_pg_queries" {
  metadata {
    name      = "daimyo-pg-queries"
    namespace = local.daimyo_ns
    labels    = merge(local.daimyo_labels, { "cnpg.io/reload" = "true" })
  }

  data = {
    custom-queries = yamlencode({
      daimyo_relation_size = {
        target_databases = ["daimyo"]
        query            = <<-SQL
          WITH relations AS (
            SELECT oid, COALESCE(pg_catalog.pg_partition_root(oid), oid) AS root
            FROM pg_catalog.pg_class
            WHERE relkind IN ('r', 'm')
          ), locked AS (
            SELECT COALESCE(i.indrelid, l.relation) AS oid
            FROM pg_catalog.pg_locks l
            LEFT JOIN pg_catalog.pg_index i ON i.indexrelid = l.relation
            WHERE l.locktype = 'relation' AND l.mode = 'AccessExclusiveLock'
              AND l.database IN (0, (SELECT oid FROM pg_catalog.pg_database WHERE datname = pg_catalog.current_database()))
          )
          SELECT n.nspname AS schemaname, c.relname,
                 SUM(pg_catalog.pg_total_relation_size(r.oid))::bigint AS total_bytes
          FROM relations r
          JOIN pg_catalog.pg_class c ON c.oid = r.root
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          WHERE r.root NOT IN (SELECT b.root FROM relations b JOIN locked ON locked.oid = b.oid)
            AND r.root NOT IN (SELECT oid FROM locked)
          GROUP BY n.nspname, c.relname
          ORDER BY total_bytes DESC NULLS LAST
          LIMIT 20
        SQL
        metrics = [
          { schemaname = { usage = "LABEL", description = "Schema of the table or materialized view" } },
          { relname = { usage = "LABEL", description = "Table or materialized view (partition root)" } },
          { total_bytes = { usage = "GAUGE", description = "Total size with indexes and TOAST, in bytes" } },
        ]
      }
    })
  }
}

resource "helm_release" "daimyo" {
  depends_on = [
    terraform_data.daimyo_chart_present,
    kubectl_manifest.daimyo_backup_store,
    kubectl_manifest.daimyo_agent_crd,
    kubectl_manifest.daimyo_schedule_crd,
    kubectl_manifest.daimyo_org_crd,
    kubectl_manifest.daimyo_workflow_crd,
    kubectl_manifest.daimyo_configbundle_crd,
    kubernetes_secret_v1.daimyo_registry,
    kubernetes_secret_v1.daimyo_tasks_registry,
    kubernetes_config_map_v1.daimyo_pg_queries,
    kubernetes_secret_v1.daimyo_postgres,
    kubernetes_secret_v1.daimyo_postgres_api,
    kubernetes_secret_v1.daimyo_postgres_engine,
    kubernetes_secret_v1.daimyo_litellm,
    kubernetes_secret_v1.daimyo_openbao,
    kubernetes_secret_v1.daimyo_s3,
    kubernetes_persistent_volume_claim_v1.daimyo_molecule_annas_downloads,
    kubernetes_config_map_v1.daimyo_step_ca_root,
    kubectl_manifest.daimyo_nats_client_certs,
    terraform_data.delphi_daimyo_namespace_grant,
  ]

  name       = "daimyo"
  repository = "oci://${local.gitlab_registry_host}/so/daimyo/charts"
  chart      = "daimyo"
  version    = "0.1.0-g${local.daimyo_chart_release}"
  namespace  = local.daimyo_ns
  wait       = true
  atomic     = true
  timeout    = 2400

  values = [yamlencode({
    fullnameOverride = "daimyo"
    # An update starts a third server beside these two and runs the migration:
    # about 114 database connections at most. daimyo-pg allows 160 (2026-12-23,
    # see postgresql.parameters below), so keep this at 2 for a new image.
    replicaCount     = 2
    imagePullSecrets = [{ name = kubernetes_secret_v1.daimyo_registry.metadata[0].name }]
    image = {
      repository = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-server"
      tag        = local.daimyo_server_tag
      pullPolicy = "IfNotPresent"
    }
    sidecarImage = {
      repository = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-sidecar"
      tag        = local.daimyo_sidecar_tag
    }
    # Two HA molecule runners spread across amd64 nodes with PDB + graceful drain.
    # Under kata-reclaim (runtime_classes.tf): the runner process holds every
    # run's grants, isolated by the wasm sandbox, so a VM stands between it and
    # the node while returning guest memory to the host between bursts.
    molecule = {
      enabled                       = true
      replicas                      = 2
      image                         = { tag = local.daimyo_molecule_tag }
      agentComponent                = local.daimyo_molecule_agent_component
      nodeSelector                  = { "kubernetes.io/arch" = "amd64" }
      runtimeClassName              = "kata-reclaim"
      terminationGracePeriodSeconds = 180
      preStopSleepSeconds           = 5
      drainTimeoutSecs              = 150
      metrics = {
        enabled = true
        port    = 9090
      }
      podDisruptionBudget = {
        enabled      = true
        minAvailable = 1
      }
      podAntiAffinity = {
        enabled = true
        type    = "preferred"
      }
      # Back `/var/lib/daimyo-molecule/runs` with a per-replica ceph-rbd PVC so
      # the tenant-isolated `.cache/` (session workspaces + memory docs)
      # survives runner restarts. Note: StatefulSet `volumeClaimTemplates` is
      # immutable, so switching an existing `emptyDir` StatefulSet requires
      # deleting `sts/daimyo-molecule` once before applying alongside the new
      # `daimyo-molecule` image pin.
      runs = {
        persistence = {
          enabled      = true
          storageClass = "ceph-rbd"
          size         = "20Gi"
        }
      }
      mounts = [
        {
          org      = "personal"
          claim    = "annas-downloads"
          path     = "/mnt/annas-personal"
          readOnly = true
        },
      ]
      extraVolumes = [
        {
          name = "annas-personal"
          persistentVolumeClaim = {
            claimName = kubernetes_persistent_volume_claim_v1.daimyo_molecule_annas_downloads.metadata[0].name
            readOnly  = true
          }
        },
      ]
      extraVolumeMounts = [
        {
          name      = "annas-personal"
          mountPath = "/mnt/annas-personal"
          readOnly  = true
        },
      ]
    }
    secrets = {
      postgres       = kubernetes_secret_v1.daimyo_postgres.metadata[0].name
      postgresApi    = kubernetes_secret_v1.daimyo_postgres_api.metadata[0].name
      postgresEngine = kubernetes_secret_v1.daimyo_postgres_engine.metadata[0].name
      # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY as env; never in the ConfigMap.
      s3 = kubernetes_secret_v1.daimyo_s3.metadata[0].name
    }
    secretFiles = {
      litellmAdminKey = {
        secretName = kubernetes_secret_v1.daimyo_litellm.metadata[0].name
        key        = "admin-key"
        mountPath  = "/etc/daimyo/secrets/litellm-admin-key"
      }
    }
    # OpenBao via the server ServiceAccount (role in openbao_daimyo.tf): a
    # projected token, logged in and renewed by the server; no standing token.
    openbao = {
      auth = "kubernetes"
      kubernetesAuth = {
        mount    = "kubernetes-aether"
        role     = "aether-k8s-daimyo-server" # vault_kubernetes_auth_backend_role.daimyo_server (tofu/home)
        audience = "https://bao.home.shdr.ch"
      }
    }
    # Unified search & RAG via Delphi (`daimyo.<org>.memory` & `daimyo.<org>.recall`):
    # authenticates keylessly with a projected K8s ServiceAccount JWT (`audience: delphi`),
    # authorized under `daimyo.` via `terraform_data.delphi_daimyo_namespace_grant`.
    # Only org `personal` permits Gemini Decision Judge egress; `seven30` and `qa` stay local-only.
    search = {
      backend = "delphi"
      delphi = {
        url              = "http://delphi.${local.delphi_namespace}.svc.cluster.local:8080"
        egressAllowed    = false
        egressOrgs       = ["personal"]
        collectionPrefix = "daimyo."
        timeoutMs        = 10000
        tokenAudience    = "delphi"
      }
    }
    # Pre-pull only where agent pods can run: the kata RuntimeClass schedules
    # on kubernetes.io/arch=amd64, and the images are amd64 (the arm pool
    # would only spend disk on them). `images` adds the per-agent
    # harness.image overrides config.harness.images does not list: without
    # it dev's first pod on a node pulled the ~1 GB omp-dev image (66 s).
    prepull = {
      nodeSelector = { "kubernetes.io/arch" = "amd64" }
      images = {
        "omp-dev"     = local.daimyo_harness_omp_dev_image
        "dev-sandbox" = local.daimyo_dev_sandbox_image
      }
    }
    config = {
      publicBaseUrl       = "https://daimyo.home.shdr.ch"
      listen              = "0.0.0.0:8080"
      apiUpstream         = "http://daimyo-api.daimyo-system.svc:80"
      deskplaneReleaseUrl = "${local.deskplane_public_url}/api/sessions/release"
      # A parked tool call waits an hour for a decision, not the 600 s default:
      # approvals raised while Shedrach was away expired unseen (visa thread,
      # 2026-11-24). Still clamped to the task's own deadline.
      toolPolicies = { approvalTimeoutSecs = 3600 }
      # The controller reconciles only CRs labelled with this instance
      # (local.daimyo_cr_labels); set explicitly rather than inheriting the
      # release fullname.
      controller = { instance = local.daimyo_instance }
      # Always-on static Nix runtime in every Kata task and session pod
      # (strictly outside /workspace so it never enters session journals; the
      # prepull DaemonSet pulls daimyo-nix onto every amd64 node).
      nix = {
        image = "registry.gitlab.home.shdr.ch/so/daimyo/daimyo-nix@${local.daimyo_nix_tag}"
        substituters = [
          "http://ncps.${local.nix_cache_namespace}.svc.cluster.local:${local.ncps_port}",
          "http://attic.${local.nix_cache_namespace}.svc.cluster.local:${local.attic_port}/aether",
          "https://cache.nixos.org",
        ]
        trustedPublicKeys = [
          "nix-cache.home.shdr.ch:BA5cmYbaozhF1DkvUP1pD1dTiV8B/xMv2HSj/ve5XmI=",
          "aether:sKnCiTyMC76DhWv4pS0/8qjABTey/YJ1fA/evBUn1Xc=",
          "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=",
          "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs=",
        ]
        storeSizeLimit = "10Gi"
      }
      harness = {
        images = {
          "claude-code"     = local.daimyo_harness_claude_code_image
          "omp"             = local.daimyo_harness_omp_image
          "strands"         = local.daimyo_harness_strands_image
          "agy"             = local.daimyo_harness_agy_image
          "workflow-runner" = local.daimyo_harness_workflow_runner_image
        }
        maxConcurrent = {
          "agy" = 10
        }
      }
      # Memory search embeds through LiteLLM; the server default alias
      # (text-embedding-3-small) is not served here (litellm_config.yaml.tftpl).
      # The built-in dreamer (§11c.3) consolidates memory on the frontier
      # tier: it reads every conversation of the window from files, turn by
      # turn, and rewrites a person's memory, so it gets the strongest model
      # Moira can route to and a budget that does not stop it mid-read (was
      # moira/balanced at $0.25 until 2026-11-23).
      # Upkeep (§11c.3): the engine dreams each namespace of every store that
      # had a conversation since its last applied dream, once a day at 04:00
      # Toronto time, applied as it finishes and revertible as one. A store
      # can set its own with PATCH /v1/memory-stores/{store}.
      # Between dreams the observer notes what a conversation added once it
      # has been quiet for 10 minutes (the default), on the balanced tier: it
      # reads one or a few conversations and adds lines, it rewrites nothing.
      # Recall (§11c.3) asks Qwen3-Embedding the way it was trained to be
      # asked, with an instruction before the question, and has the reranker
      # that mnemo uses order the candidates. Measured on the operator's
      # index with 85 questions written from its own turns (2026-11-24): the
      # right turn among the first eight for 68% bare and fused, 84% with
      # rare words weighted and the instruction, 93% reranked.
      memory = {
        embeddingModel       = "aether/wemm-embedding-omni-9b"
        embeddingQueryPrefix = "Instruct: Given a question a person asks their assistant, retrieve the passages of their past conversations that answer it\nQuery: "
        rerankModel          = "aether/qwen3-vl-reranker-8b"
        dreamerModel         = "moira/frontier"
        dreamerBudgetUsd     = 50
        observerModel        = "moira/balanced"
        observerBudgetUsd    = 2
        upkeep = {
          dreamAt  = "04:00"
          timezone = "America/Toronto"
        }
      }
      database = {
        # api and engine connections run with synchronous_commit=off (2026-12-13):
        # a commit returns before its WAL flush, so a primary crash can lose the
        # last few hundred ms of Daimyo commits (no corruption). Scoped to
        # Daimyo roles; Cicada and Metatron on daimyo-pg keep synchronous commits.
        ownerUrl  = "postgres://daimyo:__DB_PASSWORD_owner__@daimyo-pg-rw:5432/daimyo"
        apiUrl    = "postgres://daimyo_api:__DB_PASSWORD_api__@daimyo-pg-rw:5432/daimyo?options=-c%20synchronous_commit%3Doff"
        engineUrl = "postgres://daimyo_engine:__DB_PASSWORD_engine__@daimyo-pg-rw:5432/daimyo?options=-c%20synchronous_commit%3Doff"
      }
      nats = {
        default = {
          url            = local.events_nats_url
          caFile         = "/var/run/daimyo/nats-ca/ca.crt"
          clientCertFile = "/var/run/daimyo/nats-tls/default/tls.crt"
          clientKeyFile  = "/var/run/daimyo/nats-tls/default/tls.key"
        }
        streams = {
          replicas        = 3
          tasksMaxAge     = "24h"
          workflowsMaxAge = "30d"
          auditMaxAge     = "24h"
          triggersMaxAge  = "7d"
        }
        orgs = {
          for org in sort(tolist(local.daimyo_orgs)) : org => {
            url            = local.events_nats_url
            caFile         = "/var/run/daimyo/nats-ca/ca.crt"
            clientCertFile = "/var/run/daimyo/nats-tls/org-${org}/tls.crt"
            clientKeyFile  = "/var/run/daimyo/nats-tls/org-${org}/tls.key"
          }
        }
      }
      signer = {
        kind    = "transit"
        pemDir  = null
        orgs    = []
        address = "https://bao.home.shdr.ch"
        # Auth comes from openbao.auth (Kubernetes) above.
      }
      litellm = {
        upstream     = local.daimyo_litellm_upstream
        adminKeyFile = "/etc/daimyo/secrets/litellm-admin-key"
      }
      secrets = {
        kind    = "openbao"
        address = "https://bao.home.shdr.ch"
        mount   = "kv"
        # Auth comes from openbao.auth (Kubernetes) above.
        values = {}
      }
      git = {
        defaultBaseUrl = "https://gitlab.home.shdr.ch"
        adminTokenSecret = {
          path = "daimyo/gitlab-admin"
          key  = "token"
        }
      }
      metricsListen = "0.0.0.0:9090"
      storage = {
        endpoint = local.daimyo_s3_endpoint
        region   = local.daimyo_s3_region
      }
      # OTLP/HTTP traces to the in-cluster collector (-> Tempo), spec §15.4.
      otel = { endpoint = "http://otel-daemonset-opentelemetry-collector.observability.svc.cluster.local:4318/v1/traces" }
      # Task pods, sandboxes, and the daimyo-molecule runner pool run on the
      # kata-reclaim RuntimeClass (runtime_classes.tf): the same Kata, with
      # guest memory returned to the node. Under `kata` a pod's memory only
      # climbed toward its limit, and four 6-8Gi sandboxes filled talos-trinity
      # on 2026-11-18 (docs/worklogs/trinity-kata-memory-2026-11.md).
      launcher = {
        kind             = "kata"
        runtimeClass     = "kata-reclaim"
        sidecarImage     = ""
        imagePullSecrets = [kubernetes_secret_v1.daimyo_tasks_registry["personal"].metadata[0].name]
        # Persistent thin-provisioned Ceph RBD block workspaces for Pod sessions
        # with 24h cold-detach retention before CSI VolumeSnapshot compaction.
        workspace = {
          kind                   = "pvc"
          storageClass           = "ceph-rbd"
          snapshotClass          = "ceph-rbd"
          defaultSize            = "20Gi"
          pvcGraceSecs           = 86400
          compactionIntervalSecs = 300
        }
      }
    }
    orgs = [
      { name = "personal" },
      { name = "seven30" },
      { name = "qa" },
    ]
    # The chart's pre-upgrade hook migrates before any server pod rolls
    # (d58a660): `serve --roles none --migrate` with only the DB secrets, no
    # NATS/OpenBao/SA token, waiting up to 5 min for the database. A failed
    # migration fails the upgrade (atomic) and leaves the old pods running.
    # Audit-chain linking (so/daimyo 90e5a83c, migrations 0097-0101; file sets 0102) backfills
    # seq over ~10.2M audit rows at ~39 us/row (~400 s); the chart default 600 s
    # deadline is too close, so allow 30 min, inside the release timeout (2400 s).
    migrate = { enabled = true, activeDeadlineSeconds = 1800 }
    serviceAccount = {
      create = true
      name   = "daimyo-server"
    }
    rbac    = { create = true }
    service = { type = "ClusterIP", port = 80, targetPort = 8080, metricsPort = 9090 }
    pdb     = { create = true, minAvailable = 1 }
    # Ingress to task pods comes from the CiliumNetworkPolicies below (the
    # chart's NetworkPolicy selects by the wrong label); keep it off.
    networkPolicy = { create = false }
    cnpg = merge({
      enabled     = true
      clusterName = "daimyo-pg"
      instances   = 2
      imageName   = lookup(local.aether_postgres_images, "daimyo", "ghcr.io/cloudnative-pg/postgresql:17.11-standard-trixie@sha256:b310491521ece4ec0f5a44008ac607352e96bff20883833d0acd833d80d26c5b")
      # 100Gi (was 50): on 2026-12-30 both volumes passed 85% while the database
      # grew about 2 to 4 GiB per day. At 20Gi, on 2026-11-28, both instances
      # filled their volumes and stopped (CNPG "Not enough disk space"), taking
      # daimyo and Cicada down. ceph-rbd expands in place and CNPG resizes the
      # live PVCs, but the disks cannot shrink.
      storageSize = "100Gi"
      # Kyverno cnpg-require-ceph-rbd-storage Enforces this exact class.
      storageClass = "ceph-rbd"
      backup = {
        enabled     = true
        objectStore = local.daimyo_backup_store
        serverName  = contains(keys(local.aether_postgres_images), "daimyo") ? "daimyo-pg-pg19" : "daimyo-pg"
      }
      database = "daimyo"
      owner    = "daimyo"
      # Sized from 2.5 days of kubeletstats (2026-10-12/15): primary p50
      # 262m / p95 317m CPU, working set p95 235 MiB, max 313 MiB. Requests
      # keep the database out of BestEffort; no CPU limit (throttling a
      # database hurts more than it saves); memory limit well above the max.
      extraSpec = merge({
        # A pod-spec change (e.g. these resources, 2026-10-15) restarted the
        # primary in place: its Ceph RBD volume took ~4 min to move and
        # Daimyo had no primary meanwhile. Promote the replica first instead.
        primaryUpdateMethod   = "switchover"
        primaryUpdateStrategy = "unsupervised"
        smartShutdownTimeout  = local.cnpg_smart_shutdown_timeout
        # Database pods are bare pods, so Kyverno's per-namespace default never
        # reaches them and they ran at priority 0, below every app and CI job.
        # game-server pushed out delphi-cnpg-2 that way (2026-12-23 14:31 UTC).
        priorityClassName = "aether-platform"
        # Added to the operator's default queries, which stay enabled.
        monitoring = {
          customQueriesConfigMap = [{
            name = kubernetes_config_map_v1.daimyo_pg_queries.metadata[0].name
            key  = "custom-queries"
          }]
        }
        # One copy per machine (2026-12-23). The operator's default only
        # prefers this, and both copies sat on talos-neo. A primary counts as
        # dead when it reaches neither the API server nor any other copy, so
        # each stall there got a healthy primary killed (11:01, 12:27, 12:51,
        # 13:08, 13:57 UTC). If no second machine has room, the standby stays
        # Pending and the primary keeps running.
        affinity = {
          enablePodAntiAffinity = true
          podAntiAffinityType   = "required"
          topologyKey           = "kubernetes.io/hostname"
          nodeSelector          = { "kubernetes.io/arch" = "amd64" }
        }
        # 4Gi request, 8Gi limit (2026-12-26; were 768Mi/3Gi): daimyo-pg-1
        # saturated its 3Gi cgroup (99.6-99.9%, memory.events.max=73,512)
        # serving a 26 GB database, thrashing 359 GB of reads / 44.1M evictions.
        # Verified live headroom on talos-oracle (49%->60%), talos-smith
        # (69%->75%), and talos-neo (61%->66%).
        resources = {
          requests = { cpu = "300m", memory = "4Gi" }
          limits   = { memory = "8Gi" }
        }
        # Commits stalled for seconds on WAL fsync over Ceph RBD (2026-11-01:
        # IO:WalSync waits up to 0.85 s, engine pool timeouts). Timing feeds
        # cnpg_collector_wal_{write,sync}_time before deciding on walStorage.
        # Reloadable: no instance restart.
        #
        # TCP keepalives (2026-11-22): a daimyo-server pod that died left 24
        # connections Postgres still showed as idle four hours later, from an
        # address no pod owned. They held the server's advisory leader locks
        # (config controller, outbox, adoption), so no live replica reconciled
        # anything new, and with them a rollout's surge replica passed
        # max_connections (then 100). The defaults probe after 2 h idle; these drop
        # a dead client in about 90 s. Reloadable; new connections only.
        #
        # max_connections 160 (2026-12-23; was the default 100): rollouts used up
        # every slot, and locks and requests failed with error 53300. A server
        # pools at most 33 connections; two servers plus leader locks reach about
        # 80, and a rollout's third server and migration about 114. Postgres keeps
        # 3 for superusers. Restart only, same switchover as shared_buffers.
        #
        # Idle-in-transaction timeout & Ceph-RBD tuning (2026-12-13): a wedged
        # daimyo-server pod held an uncommitted `SELECT ... FROM swarms FOR UPDATE`
        # open for 41 min, exhausting the healthy replica's 10-conn engine pool
        # (HTTP 503). 60s bounds leaked row locks; shared_buffers (512MB in 2Gi
        # limit), wal_compression, max_wal_size (2GB), and random_page_cost (1.1)
        # cut WAL/read churn on Ceph RBD. shared_buffers rolls via switchover.
        #
        # WAL flush batching (2026-12-13): every commit waited on a ~25 ms Ceph RBD
        # fdatasync (pg_stat_wal since restart), and Daimyo holds its per-org audit
        # lock until commit, so requests queued behind it: 3,020 COMMITs over 1 s
        # (avg 2.25 s) and 1,156 audit-lock waits over 1 s (avg 2.7 s) since
        # 2026-12-12 22:00 UTC. The 4 MB WAL buffer filled 56,740 times. 64MB
        # wal_buffers (restart, same switchover as shared_buffers) and a 1 ms
        # commit_delay so concurrent commits share one flush. No durability change.
        # P0 tuning (2026-12-26): sized for the 8Gi container limit above
        # (shared_buffers 2GB, effective_cache_size 6GB, work_mem 16MB,
        # maintenance_work_mem 256MB, max_connections 200), explicit zstd WAL
        # compression, wal_level=replica (CNPG defaults to logical; 0 logical
        # slots/pubs/subs), track_io_timing + slow/temp/autovacuum logging, and
        # unused extension taxes disabled (pgsentinel_pgssh burned 5,174s/28h;
        # pg_lattice observer burned 1,050s + 232MB WAL with 0 bindings;
        # pg_trickle has 0 stream tables and stays preloaded only for its DDL
        # event triggers). Cluster-wide statement_timeout/lock_timeout stay
        # unset so ~400s pre-upgrade migrations and range exports cannot abort.
        postgresql = merge(try(local.pg19_cluster_overrides["daimyo"].postgresql, {}), {
          parameters = merge(local.pg19_configs["daimyo"].parameters, {
            max_connections                     = "200"
            track_io_timing                     = "on"
            track_wal_io_timing                 = "on"
            tcp_keepalives_idle                 = "60"
            tcp_keepalives_interval             = "10"
            tcp_keepalives_count                = "3"
            idle_in_transaction_session_timeout = "60s"
            shared_buffers                      = "2GB"
            effective_cache_size                = "6GB"
            work_mem                            = "16MB"
            maintenance_work_mem                = "256MB"
            max_wal_size                        = "2GB"
            wal_compression                     = "zstd"
            wal_level                           = "replica"
            random_page_cost                    = "1.1"
            wal_buffers                         = "64MB"
            commit_delay                        = "1000"
            commit_siblings                     = "5"
            log_min_duration_statement          = "500ms"
            log_temp_files                      = "0"
            log_autovacuum_min_duration         = "1000ms"
            "pgsentinel_pgssh.enable"           = "off"
            "lattice.observer_enabled"          = "off"
            "lattice.worker_enabled"            = "off"
            "pg_trickle.enabled"                = "off"
          })
        })
        }, contains(keys(local.aether_postgres_images), "daimyo") ? {
        imagePullSecrets = [{ name = kubernetes_secret_v1.daimyo_registry.metadata[0].name }]
      } : {})
    }, length(module.pg19["daimyo"].extensions) > 0 ? { extensions = concat(["vector"], module.pg19["daimyo"].extensions[*].name) } : {})
    devPostgres  = { enabled = false }
    natsAccounts = { enabled = false }
    nats         = { enabled = false }
    # Direct whole-dir mounts for the step-ca root CA and auto-rotated 24h
    # client mTLS certs so kubelet updates them atomically in place (no subPath).
    extraVolumes = concat(
      [
        {
          name = "nats-ca"
          configMap = {
            name = kubernetes_config_map_v1.daimyo_step_ca_root.metadata[0].name
          }
        },
      ],
      [
        for key in sort(keys(local.daimyo_nats_client_identities)) : {
          name = "nats-tls-${key}"
          secret = {
            secretName = "daimyo-nats-${key}-tls"
          }
        }
      ],
    )
    extraVolumeMounts = concat(
      [
        {
          name      = "nats-ca"
          mountPath = "/var/run/daimyo/nats-ca"
          readOnly  = true
        },
      ],
      [
        for key in sort(keys(local.daimyo_nats_client_identities)) : {
          name      = "nats-tls-${key}"
          mountPath = "/var/run/daimyo/nats-tls/${key}"
          readOnly  = true
        }
      ],
    )
    # Measured per pod: CPU p50 30m / p99 119m, working set p50 25 MiB /
    # p99 75 MiB; bursts to ~400 MiB stream large workspace files.
    resources = {
      requests = { cpu = "100m", memory = "128Mi" }
      limits   = { cpu = "2", memory = "2Gi" }
    }
  })]
}

# (The OpenBao Kubernetes-auth role lives in openbao_daimyo.tf next to the
# policy: vault resources must share one module scope. The server
# ServiceAccount itself comes from the chart's rbac.)

resource "kubernetes_manifest" "daimyo_tasks_egress" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-tasks-egress"
      namespace = "${each.key}-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {}
      # Default-deny both ways: the only ingress is the engine on 8080, and
      # egress is the allowlist below. Sandboxes share this namespace and are
      # driven through pod exec, not the pod network.
      enableDefaultDeny = {
        egress  = true
        ingress = true
      }
      ingress = [
        {
          # The engine reaches agent pods by pod IP on 8080 (chart P5).
          fromEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
      ]
      egress = concat([
        {
          toEndpoints = [{
            matchLabels = {
              "k8s-app"                     = "kube-dns"
              "io.kubernetes.pod.namespace" = "kube-system"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
            # Only in-cluster names and the allowlisted hosts resolve; the
            # task namespaces are outside aether-cluster-baseline's blanket
            # DNS allow (cilium.tf), so this list is the whole DNS policy.
            # `**.` covers every search-path expansion (ndots 5).
            rules = { dns = concat(
              [{ matchPattern = "**.cluster.local" }],
              [for host in local.daimyo_tasks_fqdns[each.key] : { matchName = host }],
            ) }
          }]
        },
        {
          # The Daimyo API the sidecar's API grant points at (apiUpstream).
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{ ports = [
            { port = "80", protocol = "TCP" },
            { port = "8080", protocol = "TCP" },
          ] }]
        },
        {
          # LiteLLM model gateway (spec §18.1; cluster DNS).
          toEndpoints = [{
            matchLabels = {
              "app"                         = "litellm"
              "io.kubernetes.pod.namespace" = "litellm"
            }
          }]
          toPorts = [{ ports = [{ port = "4000", protocol = "TCP" }] }]
        },
        {
          # Sidecar OTLP/HTTP spans to the node collector (spec §15.4).
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/instance"  = "otel-daemonset"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "io.kubernetes.pod.namespace" = "observability"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        {
          # GitLab HTTPS (git grants + registry pulls), npm/pypi (spec §18.1),
          # the GitLab container registry, and SeaweedFS S3 (the sidecar's
          # session workspace snapshot/restore via presigned URLs, §11a.2):
          # FQDN egress, no broad CIDR.
          toFQDNs = [for host in local.daimyo_tasks_fqdns_common : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        ], [
        # Cicada's MCP (cicada.tf `[agents] mcp_url`). Only the cicada org's
        # task pods; the matching ingress is cicada_ingress.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "cicada"
              "io.kubernetes.pod.namespace" = "cicada"
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        } if contains(local.daimyo_cicada_orgs, org)
        ], [
        # Cicada's ci_exec sandboxes fetch crates, Go modules and pinned
        # tools (local.daimyo_cicada_build_fqdns).
        for org in [each.key] : {
          toFQDNs = [for host in local.daimyo_cicada_build_fqdns : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if contains(local.daimyo_cicada_orgs, org)
        ], [
        # The dev agent's package registries and toolchain downloads
        # (local.daimyo_personal_build_fqdns) need HTTPS as well as the DNS
        # allowlist above; the common rule only covers the common list.
        for org in [each.key] : {
          toFQDNs = [for host in local.daimyo_personal_build_fqdns : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # Polymarket's public read-only market data for the Orion `polymarket`
        # skill (local.daimyo_personal_polymarket_fqdns); HTTPS GET only.
        for org in [each.key] : {
          toFQDNs = [for host in local.daimyo_personal_polymarket_fqdns : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # YouTube transcripts for the Orion `youtube-content` skill
        # (local.daimyo_personal_youtube_fqdns); HTTPS only.
        for org in [each.key] : {
          toFQDNs = [for host in local.daimyo_personal_youtube_fqdns : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # Google Antigravity CLI endpoints (operator-only orgs: personal + seven30).
        for org in [each.key] : {
          toFQDNs = [for host in local.daimyo_personal_agy_fqdns : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if contains(local.daimyo_agy_orgs, org)
        ], [
        # Deskplane's MCP server (`web`/`browser` MCP grants for orgs in
        # local.daimyo_deskplane_orgs; no client auth on older callers, so
        # this rule and deskplane_mcp_daimyo_ingress form the network boundary).
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "deskplane"
              "app.kubernetes.io/component" = "mcp"
              "io.kubernetes.pod.namespace" = "deskplane"
            }
          }]
          toPorts = [{ ports = [{ port = "8100", protocol = "TCP" }] }]
        } if contains(local.daimyo_deskplane_orgs, org)
        ], [
        # A `tunnel` grant's sidecar client dials Deskplane's tunnel endpoint
        # (wss://<deskplane_host>/api/tunnel) through Caddy with a task token,
        # so the task's own Deskplane browser can load its localhost (§9.5).
        for org in [each.key] : {
          toFQDNs = [{ matchName = local.deskplane_host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if contains(local.daimyo_deskplane_orgs, org)
        ], [
        # pop's MCP server, https://pop.home.shdr.ch/mcp/<org> through Caddy:
        # the `pop` grant authenticates with a task token pop verifies.
        for org in [each.key] : {
          toFQDNs = [{ matchName = "pop.home.shdr.ch" }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if contains(local.daimyo_pop_orgs, org)
        ], [
        # Orion's notes MCP (/api/mcp/notes): the `orion` and coordinator agents'
        # notes grants (Daimyo task tokens, aud orion-notes) and the keeper's.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "orion"
              "io.kubernetes.pod.namespace" = local.orion_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.orion_port), protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # SnapOtter's API: the `orion` agent's `snapotter` http grant. The
        # sidecar adds a tools:use-scoped key (OpenBao orgs/personal/snapotter);
        # without it a task reaches only SnapOtter's login and job downloads.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "snapotter"
              "io.kubernetes.pod.namespace" = "snapotter"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.snapotter_port), protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # Nextcloud over WebDAV: the `orion` agent's internal `nextcloud_files`
        # http grant (Orion chart values). The task's sidecar streams a
        # workspace file to or from it when a nextcloud tool call carries one,
        # with the same account's app password (OpenBao
        # orgs/personal/nextcloud-files); without it Nextcloud answers 401.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = merge(local.nextcloud_server_labels, {
              "io.kubernetes.pod.namespace" = local.nextcloud_namespace
            })
          }]
          toPorts = [{ ports = [{ port = "80", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # Pharos book upload (PUT /mcp/books/<name>): the `orion` agent's
        # internal `pharos_books` http grant, where the sidecar sends
        # pharos_import_book's file. It adds the Pharos MCP bearer (OpenBao
        # orgs/personal/pharos-mcp); Pharos refuses /mcp without it and
        # everything else without a browser session.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "pharos"
              "io.kubernetes.pod.namespace" = local.pharos_namespace
            }
          }]
          # Explicitly empty. kubernetes_manifest keeps, per list index, a
          # field the config leaves out when the prior object had one there:
          # this rule took the index the toFQDNs rule below used to hold and
          # inherited its hosts, and Cilium marked the whole policy invalid
          # ("combining ToFQDNs and ToEndpoints is not supported yet",
          # 2026-11-24). Check `kubectl get cnp` VALID after inserting a rule.
          toFQDNs = []
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # trip-planner's `flights` grant: fli, in-cluster without client auth
        # (trip_planner.tf), so this rule is its access boundary.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "fli"
              "io.kubernetes.pod.namespace" = local.fli_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.fli_port), protocol = "TCP" }] }]
        } if contains(local.trip_planner_orgs, org)
        ], [
        # trip-planner's keyless public MCP grants (Kiwi, Skiplagged,
        # trivago, Ferryhopper).
        for org in [each.key] : {
          toFQDNs = [for host in local.trip_planner_public_mcp_hosts : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if contains(local.trip_planner_orgs, org)
        ], [
        # Meridian (meridian.tf): the MCP and skills gateway. An agent reaches
        # it with a task token for audience `meridian`; what the agent may use
        # there is Meridian's `access`. Last in the list on purpose: a rule
        # added in the middle shifts the ones after it, and kubernetes_manifest
        # then carries fields across (see the Pharos rule above).
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "meridian"
              "io.kubernetes.pod.namespace" = local.meridian_namespace
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        } if org == "personal"
        ], [
        # Nix binary caches (nix_cache.tf): ncps pull-through proxy and Attic
        # pushable cache, reached over in-cluster HTTP from personal and Cicada
        # sandboxes/tasks. Appended last so prior list indices never shift.
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "ncps"
              "io.kubernetes.pod.namespace" = local.nix_cache_namespace
            }
          }]
          toFQDNs = []
          toPorts = [{ ports = [{ port = tostring(local.ncps_port), protocol = "TCP" }] }]
        } if org == "personal" || contains(local.daimyo_cicada_orgs, org)
        ], [
        for org in [each.key] : {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "attic"
              "io.kubernetes.pod.namespace" = local.nix_cache_namespace
            }
          }]
          toFQDNs = []
          toPorts = [{ ports = [{ port = tostring(local.attic_port), protocol = "TCP" }] }]
        } if org == "personal" || contains(local.daimyo_cicada_orgs, org)
        ], [
        # Standalone Seven30 Meridian (seven30/infra): reached over HTTPS via
        # Caddy from seven30 task pods only (aud=meridian task token). Appended
        # last so prior list indices never shift.
        for org in [each.key] : {
          toFQDNs = [{ matchName = "meridian.mars.seven30.xyz" }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if org == "seven30"
        ], [
        # Pop preview deploys from seven30 task pods (ivy's `pop` + `pop-s3`
        # grants: https://pop.home.shdr.ch/v1/projects with an aud=pop task
        # token trusted in pop.tf, plus presigned blob PUTs to
        # https://s3.home.shdr.ch/pop/blobs). Appended last so prior list
        # indices never shift.
        for org in [each.key] : {
          toFQDNs = [
            { matchName = "pop.home.shdr.ch" },
            { matchName = "s3.home.shdr.ch" },
          ]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        } if org == "seven30"
      ])
    }
  }
}

# Sandbox pods share `<org>-tasks` with task pods, so daimyo_tasks_egress
# (endpointSelector {}) lets them reach every service a task may. A sandbox
# has no sidecar and no credentials: it is driven by pod exec, and the code
# in it is the agent's. Deny it the credential-gated in-cluster services
# (Deskplane MCP, LiteLLM, the Daimyo API); Cilium denies beat any allow.
# The Daimyo deny names the API and metrics ports (80, 8080, 9090) rather
# than the whole pod, so that swarm sandboxes can reach the server's git-only
# listener on 8082 (daimyo_swarm_sandbox_git_egress below). No other policy
# allows 8082, so the namespace's default deny still blocks it for every
# other sandbox.
resource "kubernetes_manifest" "daimyo_sandbox_egress_deny" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-sandbox-egress-deny"
      namespace = "${each.key}-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchExpressions = [{ key = "daimyo.shdr.ch/sandbox", operator = "Exists" }]
      }
      egressDeny = [
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "deskplane"
              "app.kubernetes.io/component" = "mcp"
              "io.kubernetes.pod.namespace" = "deskplane"
            }
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "litellm"
              "io.kubernetes.pod.namespace" = "litellm"
            }
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{ ports = [
            { port = "80", protocol = "TCP" },
            { port = "8080", protocol = "TCP" },
            { port = "9090", protocol = "TCP" },
          ] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "snapotter"
              "io.kubernetes.pod.namespace" = "snapotter"
            }
          }]
        },
      ]
    }
  }
}

# Swarm sandboxes (one Kata pod per swarm whose roles run in a shared VM)
# reach Daimyo's git proxy, and only it: daimyo-server serves /v1/git alone
# on a separate listener, port 8082 `git`. Builders clone and push through it
# with exec-scoped tokens, so no Git credential ever sits in the VM. The API
# ports stay denied by daimyo_sandbox_egress_deny above.
resource "kubernetes_manifest" "daimyo_swarm_sandbox_git_egress" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-swarm-sandbox-git-egress"
      namespace = "${each.key}-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = { "daimyo.shdr.ch/swarm-sandbox" = "true" }
      }
      egress = [{
        toEndpoints = [{
          matchLabels = {
            "app.kubernetes.io/name"      = "daimyo"
            "app.kubernetes.io/component" = "server"
            "io.kubernetes.pod.namespace" = local.daimyo_ns
          }
        }]
        toPorts = [{ ports = [{ port = "8082", protocol = "TCP" }] }]
      }]
    }
  }
}

# Molecule runner pool network policy (`daimyo-system`):
# - Ingress is strictly default-deny: only `daimyo-server` may dial `:8090`
#   and only `otel-cluster`'s standalone collector may scrape `:9090`.
# - Egress explicitly denies `kube-apiserver` (runners never call the K8s API)
#   and starts in audit-first mode (`enableDefaultDeny.egress = false`) with
#   the full expected destination allowlist below. After 48h of Hubble flow
#   verification confirming zero unexpected destinations, flip `egress = true`.
resource "kubernetes_manifest" "daimyo_molecule_network_policy" {
  depends_on = [helm_release.daimyo]

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-molecule-network-policy"
      namespace = local.daimyo_ns
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name"      = "daimyo"
          "app.kubernetes.io/component" = "molecule"
        }
      }
      enableDefaultDeny = {
        ingress = true
        egress  = false
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{ ports = [{ port = "8090", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{ ports = [{ port = "9090", protocol = "TCP" }] }]
        },
      ]
      egressDeny = [{ toEntities = ["kube-apiserver"] }]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "k8s-app"                     = "kube-dns"
              "io.kubernetes.pod.namespace" = "kube-system"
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
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
              "io.kubernetes.pod.namespace" = local.daimyo_ns
            }
          }]
          toPorts = [{ ports = [
            { port = "80", protocol = "TCP" },
            { port = "8080", protocol = "TCP" },
          ] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "litellm"
              "io.kubernetes.pod.namespace" = "litellm"
            }
          }]
          toPorts = [{ ports = [{ port = "4000", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/instance"  = "otel-daemonset"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "io.kubernetes.pod.namespace" = "observability"
            }
          }]
          toPorts = [{ ports = [{ port = "4318", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "deskplane"
              "app.kubernetes.io/component" = "mcp"
              "io.kubernetes.pod.namespace" = "deskplane"
            }
          }]
          toPorts = [{ ports = [{ port = "8100", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "orion"
              "io.kubernetes.pod.namespace" = local.orion_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.orion_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "snapotter"
              "io.kubernetes.pod.namespace" = "snapotter"
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.snapotter_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = merge(local.nextcloud_server_labels, {
              "io.kubernetes.pod.namespace" = local.nextcloud_namespace
            })
          }]
          toPorts = [{ ports = [{ port = "80", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "pharos"
              "io.kubernetes.pod.namespace" = local.pharos_namespace
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "meridian"
              "io.kubernetes.pod.namespace" = local.meridian_namespace
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app"                         = "fli"
              "io.kubernetes.pod.namespace" = local.fli_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.fli_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "metatron"
              "io.kubernetes.pod.namespace" = local.metatron_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.metatron_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "mnemo"
              "io.kubernetes.pod.namespace" = local.mnemo_namespace
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.mnemo_port), protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "app.kubernetes.io/name"      = "cicada"
              "io.kubernetes.pod.namespace" = local.cicada_ns
            }
          }]
          toPorts = [{ ports = [{ port = tostring(local.cicada_port), protocol = "TCP" }] }]
        },
        {
          # SeaweedFS S3 (journals/snapshots), GitLab, Pop, Deskplane tunnel,
          # standalone Meridian, and public read-only APIs/MCPs across orgs.
          toFQDNs = [for host in distinct(flatten(values(local.daimyo_tasks_fqdns))) : { matchName = host }]
          toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        },
        {
          # Baku's internal streaming HTTP file server (baku.tf, :8023) for
          # Orion's `baku_files` Daimyo `fileRules` grant. Appended last so
          # prior list indices never shift.
          toEndpoints = [{
            matchLabels = {
              "app"                         = "baku"
              "io.kubernetes.pod.namespace" = local.mcp_namespace
            }
          }]
          toFQDNs = []
          toPorts = [{ ports = [{ port = tostring(local.mcp_baku_files_port), protocol = "TCP" }] }]
        },
      ]
    }
  }
}

# --- HTTPRoute: daimyo.home.shdr.ch ------------------------------------------------
# LAN Caddy already routes `*.home.shdr.ch` to the Gateway VIP (Caddyfile.j2
# wildcard); in-cluster routing is this HTTPRoute on main-gateway. Follows
# the claude.tf route shape (sectionName http + X-Forwarded-Proto).

resource "kubernetes_manifest" "daimyo_route" {
  depends_on = [helm_release.daimyo]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "daimyo"
      namespace = local.daimyo_ns
      labels    = local.daimyo_labels
    }
    spec = {
      parentRefs = [{
        name        = "main-gateway"
        namespace   = "default"
        sectionName = "http"
      }]
      hostnames = [local.daimyo_host]
      rules = [{
        filters = [{
          type = "RequestHeaderModifier"
          requestHeaderModifier = {
            set = [{ name = "X-Forwarded-Proto", value = "https" }]
          }
        }]
        backendRefs = [{
          name = local.daimyo_svc_name
          port = 80
        }]
      }]
    }
  }
}

# --- Bootstrap Org/Project/Agent CRs (spec §6.1) ------------------------------------
# In tofu for now (the assignment): each org's own repos will own these
# through the GitLab Agent later. personal/project `personal` carries the
# `echo` agent (echo.say, 1 USD model grant on the cheap real alias above).

resource "kubectl_manifest" "daimyo_org" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Org"
    metadata = {
      name   = each.key
      labels = each.key == "qa" ? local.daimyo_qa_labels : local.daimyo_cr_labels
    }
    spec = merge(
      {
        # personal: only shdrch. qa: only shdrch + the daimyo-smoke service
        # account (which drives the e2e campaign as user:service-account-daimyo-smoke),
        # never arbitrary aether-realm accounts (e.g. unprivileged pentest users).
        # qa also trusts the memory eval's issuer (daimyo_memory_eval.tf): its
        # `sub` maps with the prefix `user:eval-`, so that key names only
        # `eval-…` persons.
        issuers = concat(
          [
            for username in(
              each.key == "personal" ? tolist(["shdrch"]) :
              each.key == "qa" ? tolist(["shdrch", "service-account-daimyo-smoke"]) :
              tolist([])
              ) : {
              issuer         = "https://auth.shdr.ch/realms/aether"
              audiences      = ["daimyo"]
              principal      = { claim = "preferred_username", prefix = "user:" }
              groups         = { claim = "groups" }
              requiredClaims = { preferred_username = username }
            }
          ],
          each.key == "qa" ? [{
            issuer    = local.memory_eval_issuer_url
            audiences = ["daimyo"]
            # Only the exact prefix `user:` yields a user; `user:eval-` made
            # each eval person a service, whose memory namespace is not
            # users/eval-…, so every memory call was policy-denied. The
            # required claim keeps the key to `eval-…` persons.
            principal      = { claim = "sub", prefix = "user:" }
            requiredClaims = { sub = "eval-*" }
          }] : [],
        )
        namespaces = { config = "org-${each.key}", tasks = "${each.key}-tasks" }
        # personal: 20 hot sessions (default 5). Orion threads, coordinators,
        # dev, trip-planner, rogue and Orion's spare session share the cap; at
        # 5 the LRU eviction put threads idle 1-4 min cold.
        # Cicada orgs: 10 sessions, 16 tasks (2026-11-22). seven30/buyerfact
        # runs five writers and seven30/beacon two, with a planner each;
        # reviewer runs are tasks on top of the writers' and planners' turns.
        # It was 8 sessions from earlier the same day and 5 before that, when
        # the reconciler was refused 2-15 writer sessions an hour. Each writer
        # also holds a 3-CPU-limit CI sandbox, so the task namespace's
        # sandbox-large limits.cpu quota (32) fits seven writers.
        # personal adds them to its 20 for Orion's threads and coordinators.
        quotas = merge(
          { concurrentTasks = 10 },
          each.key == "seven30" ? { concurrentSessions = 10, concurrentTasks = 16 } : {},
          # 13 fits live personal-tasks limits.memory (144Gi, ~9.4Gi/sandbox); raise to 15 after !693 lands 176Gi on main.
          each.key == "personal" ? { concurrentSessions = 30, concurrentTasks = 26, concurrentSandboxes = 13 } : {},
        )
        storage = { bucket = "daimyo-${each.key}" }
        secrets = { openbaoPath = "orgs/${each.key}" }
      },
      # personal has no monthly cap. Admission reserves a thread's whole
      # budgetUsd ($200 for Orion), so a $500 cap refused every Orion send once
      # the month's spend passed $300. The per-agent budgetUsd caps still apply.
      each.key == "personal" ? {} : { budget = { monthlyUsd = 500 } },
      contains(local.daimyo_litellm_team_orgs, each.key) ? { litellm = { team = each.key } } : {},
      contains(["personal", "seven30"], each.key) ? {
        # Each org has resource-class turn pools:
        # - cicada-stateless: lightweight review/plan/triage/audit turns (no Kata build sandbox)
        #   so 1-3m audit-release/decide/review turns never queue behind 30-50m builders.
        # - cicada-agents: catch-all for heavy/sandboxed turns (builder, releaser, verifier, etc.),
        #   capped at 8 on personal while Neo is under memory pressure.
        # - cicada-triage: workflow-level cap at 3 so admitted decide turns never starve builds.
        # Keep default overdueAfter (24h anti-starvation floor) so waited low-priority work never
        # overrides owner priority-1 turns or preferred operations.
        leaseGroups = {
          cicada-triage = { capacity = 3, projects = ["cicada"] }
          cicada-stateless = {
            capacity            = each.key == "personal" ? 6 : 8
            projects            = ["cicada"]
            agents              = ["reviewer", "reviewer-agy", "lead", "triage", "decision"]
            lifetime            = "turn"
            preferredOperations = ["audit-release", "decide"]
          }
          cicada-agents = {
            capacity            = each.key == "personal" ? 8 : 10
            projects            = ["cicada"]
            lifetime            = "turn"
            preferredOperations = ["verify-integration", "verify-outcome", "rebase"]
          }
        }
      } : {},
      each.key == "seven30" ? {
        issuers = concat([
          {
            issuer    = "https://auth.shdr.ch/realms/seven30"
            audiences = ["daimyo"]
            principal = { claim = "preferred_username", prefix = "user:" }
            groups    = { claim = "groups" }
          },
          {
            issuer         = "https://gitlab.home.shdr.ch"
            audiences      = ["daimyo"]
            principal      = { claim = "project_path", prefix = "ci:" }
            requiredClaims = { namespace_path = "seven30*" }
          },
          # Aether-realm sign-ins (Cicada's UI): Seven30 developers by realm
          # role (an array claim: any element matches), and the operator.
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "preferred_username", prefix = "user:" }
            groups         = { claim = "groups" }
            requiredClaims = { groups = "seven30-developer" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "preferred_username", prefix = "user:" }
            groups         = { claim = "groups" }
            requiredClaims = { preferred_username = "shdrch" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "foundry-cicada", preferred_username = "service-account-foundry-cicada" }
          },
        ], local.daimyo_cicada_issuers)
      } : {},
      # personal: the operator, Orion's service account, Metatron's service
      # account, Meridian's token-exchange service account (MCP discovery/tool
      # listing only; forbidden from every Cedar action by policy
      # `meridian-service`), and Cicada's machine principals. Service-account
      # tokens need both `azp` and `preferred_username`: `azp` alone would also
      # match the operator's tokens exchanged through Orion, Metatron, or
      # Meridian.
      each.key == "personal" ? {
        issuers = concat([
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "preferred_username", prefix = "user:" }
            groups         = { claim = "groups" }
            requiredClaims = { preferred_username = "shdrch" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "orion", preferred_username = "service-account-orion" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "metatron", preferred_username = "service-account-metatron" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "meridian-exchange", preferred_username = "service-account-meridian-exchange" }
          },
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "inquest-workflow", preferred_username = "service-account-inquest-workflow" }
          },
          ], local.turmeric_investigator_enabled ? [
          {
            issuer         = "https://auth.shdr.ch/realms/aether"
            audiences      = ["daimyo"]
            principal      = { claim = "azp", prefix = "svc:" }
            requiredClaims = { azp = "turmeric-runtime", preferred_username = "service-account-turmeric-runtime" }
          }
        ] : [], local.daimyo_cicada_issuers)
      } : {},
      # personal: per-agent GitLab identities over the org's group grants and
      # the read-only `dev` ServiceAccount kubernetes grants bind. `values()`
      # flattens the filtered map so `merge` adds these attributes themselves;
      # a bare conditional would need null placeholders for the other orgs,
      # and an unflattened map would add a "personal" attribute to the spec.
      values({ for name, extra in {
        personal = merge(
          {
            git = {
              identity     = "perAgent"
              allowedRepos = ["so/*", "seven30/*"]
            }
            kubernetes = { serviceAccounts = ["dev"] }
            # Meridian (meridian.tf) calls Deskplane, pop, Turmeric, Acta, Augur,
            # Delphi and Metatron as the agent that called it (including `dev`,
            # `investigator`, and `verifier`): it exchanges the agent's `meridian` token
            # here, at the org's token endpoint, for one addressed to the target server.
            # No other audience is exchanged.
            tokenExchange = [
              { from = "meridian", to = ["deskplane", "pop", "turmeric", "acta", "augur", "delphi", "metatron"] },
              { from = "deskplane", to = ["pop"] },
            ]
            # Rogue keeps external trust: public web tools through Deskplane and
            # its qbittorrent grant through Meridian (orion.tf). LiteLLM stays
            # for its models.
            externalAgents = {
              allowedHosts = ["deskplane-mcp.deskplane.svc", "litellm.litellm.svc.cluster.local", "meridian.${local.meridian_namespace}.svc.cluster.local"]
            }
          },
          local.inquest_v2_daimyo_webhooks ? {
            webhooks = [
              {
                # Grafana 13.2 native webhook HMAC-SHA256: signs
                # `<unix-seconds>:<raw-body>` as hex into
                # `X-Grafana-Alerting-Signature` (no `sha256=` prefix).
                name = "signal-grafana"
                verify = {
                  hmacSha256 = {
                    secret          = "orgs/personal/webhooks/signal-grafana"
                    header          = "X-Grafana-Alerting-Signature"
                    timestampHeader = "X-Grafana-Alerting-Signature-Timestamp"
                    separator       = ":"
                    prefix          = ""
                  }
                }
              },
              {
                name = "signal-turmeric"
                verify = {
                  hmacSha256 = {
                    secret = "orgs/personal/webhooks/signal-turmeric"
                  }
                }
              },
              {
                name = "signal-metatron"
                verify = {
                  hmacSha256 = {
                    secret = "orgs/personal/webhooks/signal-metatron"
                  }
                }
              },
            ]
          } : {},
        )
        # seven30: per-agent GitLab users limited to seven30's repositories
        # (Cicada decision 126), so no seven30 agent can push to so/*. A
        # Cicada agent's commits still read as Cicada: Cicada sets the Agent's
        # own git.author (cicada.tf [agents] git_author).
        seven30 = {
          git = {
            identity     = "perAgent"
            allowedRepos = ["seven30/*"]
          }
          tokenExchange = [
            { from = "meridian", to = ["foundry-web", "pop", "deskplane"] },
            { from = "deskplane", to = ["pop"] },
          ]
        }
      } : name => extra if name == each.key })...
    )
  })
}

resource "kubectl_manifest" "daimyo_project" {
  for_each   = local.daimyo_orgs
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Project"
    metadata = {
      name      = each.key
      namespace = "org-${each.key}"
      labels    = each.key == "qa" ? local.daimyo_qa_labels : local.daimyo_cr_labels
    }
    spec = {
      description = {
        personal = "Personal agents."
        seven30  = "Seven30 agents."
        qa       = "End-to-end test campaign agents."
        cicada   = "Cicada software factory agents."
      }[each.key]
    }
  })
}

# Ivy releases its Agent through the API; infrastructure owns its project,
# CI permission and model ceiling, not the release's Agent fields.
resource "kubectl_manifest" "daimyo_ivy_project" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Project"
    metadata = {
      name      = "ivy"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = { description = "Ivy: verified design kits from Marrow product kits." }
  })
}

resource "kubectl_manifest" "daimyo_ivy_ci_policy" {
  depends_on = [kubectl_manifest.daimyo_ivy_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "ivy-ci-deploy"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "permit (principal == Service::\"ci:seven30/ivy\", action in [Action::\"agent::create\", Action::\"agent::update\"], resource == Agent::\"ivy\");"
    }
  })
}

resource "kubectl_manifest" "daimyo_ivy_model_allowlist" {
  depends_on = [kubectl_manifest.daimyo_ivy_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "ivy-model-allowlist"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "ivy"
      description = "Model ceiling for API-managed Ivy releases. Never invoked."
      harness = {
        kind  = "claude-code"
        model = "claude/opus-5-5"
        tools = {}
      }
      grants = [
        { name = "models", model = { models = ["claude/opus-5-5"], budgetUsd = 1 } },
      ]
    }
  })
}

# Cicada creates the daimyo project of each repository it runs when it first
# loads it (Cicada decision 123). The projects aether used to create for
# molecule, turmeric, buyerfact, beacon and helios hold live agents, so they
# leave tofu's state and stay in the cluster.
removed {
  from = kubectl_manifest.daimyo_cicada_repo_project

  lifecycle {
    destroy = false
  }
}

resource "kubectl_manifest" "daimyo_echo_bundle" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "ConfigBundle"
    metadata = {
      name      = "echo"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      versions = [
        { version = 1, contents = { model = local.daimyo_echo_model } },
      ]
    }
  })
}

resource "kubectl_manifest" "daimyo_echo_agent" {
  depends_on = [kubectl_manifest.daimyo_echo_bundle]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "echo"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "personal"
      description = "Echoes its input."
      contract    = "v1"
      image       = local.daimyo_echo_image
      resources   = { cpu = "250m", memory = "256Mi", workspace = "512Mi" }
      operations = [
        {
          name        = "say"
          inputSchema = { type = "object" }
          outputSchema = {
            type       = "object"
            required   = ["echo"]
            properties = { echo = { type = "object" } }
          }
        },
      ]
      config = { bundle = "echo", version = 1 }
      grants = [
        { name = "models", model = { models = [local.daimyo_echo_model], budgetUsd = 1 } },
      ]
      endpoints = { stable = { revision = "latest" } }
    }
  })
}

# Org `qa` (e2e test campaign): the same `echo` agent as personal's, and the
# org Policies campaign agents need. Tasks get no baseline permits (§7.4):
# the baseline only forbids calls and sandbox classes outside the revision's
# `calls`/`sandboxes` and sandboxes the task does not own, so these permits
# (mirroring the daimyo repo's deploy/e2e/m3-agents.yaml) make each agent's
# declared `calls` and `sandboxes` exactly what it may use.
resource "kubectl_manifest" "daimyo_qa_echo_bundle" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "ConfigBundle"
    metadata = {
      name      = "echo"
      namespace = "org-qa"
      labels    = local.daimyo_qa_labels
    }
    spec = {
      versions = [
        { version = 1, contents = { model = local.daimyo_echo_model } },
      ]
    }
  })
}

resource "kubectl_manifest" "daimyo_qa_echo_agent" {
  depends_on = [kubectl_manifest.daimyo_qa_echo_bundle]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "echo"
      namespace = "org-qa"
      labels    = local.daimyo_qa_labels
    }
    spec = {
      project     = "qa"
      description = "Echoes its input."
      contract    = "v1"
      image       = local.daimyo_qa_echo_image
      resources   = { cpu = "250m", memory = "256Mi", workspace = "512Mi" }
      operations = [
        {
          name        = "say"
          inputSchema = { type = "object" }
          outputSchema = {
            type       = "object"
            required   = ["echo"]
            properties = { echo = { type = "object" } }
          }
        },
      ]
      config = { bundle = "echo", version = 1 }
      grants = [
        { name = "models", model = { models = [local.daimyo_echo_model], budgetUsd = 1 } },
      ]
      endpoints = { stable = { revision = "latest" } }
    }
  })
}

resource "kubectl_manifest" "daimyo_qa_policy" {
  for_each = {
    "task-invoke"         = "permit (principal is Task, action == Action::\"agent::invoke\", resource is Operation);"
    "task-sandbox-create" = "permit (principal is Task, action == Action::\"sandbox::create\", resource is SandboxClass);"
    "task-sandbox-use"    = "permit (principal is Task, action in [Action::\"sandbox::use\", Action::\"sandbox::delete\"], resource is Sandbox);"
    # A delegating task follows its child (`GET /v1/tasks/<child>/events`):
    # it may read the tasks it created, and only those.
    "task-read-own" = "permit (principal is Task, action == Action::\"task::read\", resource is Task) when { resource.owner == principal.sub };"
    # The campaign client is a Service; the baseline's workflow permits cover
    # Users only. It starts and reads workflows, and reads and cancels the
    # runs it started (I-D6).
    "service-workflow-start"     = "permit (principal is Service, action in [Action::\"workflow::start\", Action::\"workflow::read\"], resource is Workflow);"
    "service-workflow-run-owner" = "permit (principal is Service, action in [Action::\"workflow::read\", Action::\"workflow::cancel\"], resource is WorkflowRun) when { resource.owner == principal.sub };"
  }
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.key
      namespace = "org-qa"
      labels    = local.daimyo_qa_labels
    }
    spec = { text = each.value }
  })
}

# Task delegation remains restricted by each caller revision's calls allowlist.
resource "kubectl_manifest" "daimyo_personal_task_policy" {
  for_each = {
    "task-invoke"   = "permit (principal is Task, action == Action::\"agent::invoke\", resource is Operation);"
    "task-read-own" = "permit (principal is Task, action == Action::\"task::read\", resource is Task) when { resource.owner == principal.sub };"
  }
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.key
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = { text = each.value }
  })
}

# Allow seven30 agents to invoke declared spec.calls subagents and read child tasks.
# Baseline policy baseline-task-calls still strictly enforces each caller revision's calls allowlist.
resource "kubectl_manifest" "daimyo_seven30_task_policy" {
  for_each = {
    "task-invoke"   = "permit (principal is Task, action == Action::\"agent::invoke\", resource is Operation);"
    "task-read-own" = "permit (principal is Task, action == Action::\"task::read\", resource is Task) when { resource.owner == principal.sub };"
  }
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.key
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = { text = each.value }
  })
}

# Orgs Cicada works in (daimyo_cicada_orgs): the cicada service account
# (Service principal `svc:cicada`, entity uid Service::"svc:cicada",
# attributes name and sub both "svc:cicada") writes Agents, creates a project
# for each repository it onboards (Cicada decision 123) and drives sandboxes
# and sessions. The baseline already permits a Service agent::read,
# task::read, task::cancel, session::create and artifact::read; these cover
# the rest, and only this one principal.
locals {
  daimyo_cicada_policies = {
    "service-agents"    = "permit (principal == Service::\"svc:cicada\", action in [Action::\"agent::create\", Action::\"agent::update\", Action::\"agent::delete\", Action::\"agent::read\"], resource is Agent);"
    "service-sandboxes" = "permit (principal == Service::\"svc:cicada\", action in [Action::\"sandbox::create\", Action::\"sandbox::use\", Action::\"sandbox::delete\"], resource);"
    # session::create targets an Operation; use/read/close target the Session.
    "service-sessions"  = "permit (principal == Service::\"svc:cicada\", action in [Action::\"session::create\", Action::\"session::use\", Action::\"session::read\", Action::\"session::close\"], resource);"
    "service-tasks"     = "permit (principal == Service::\"svc:cicada\", action in [Action::\"task::read\", Action::\"task::cancel\"], resource is Task);"
    "service-artifacts" = "permit (principal == Service::\"svc:cicada\", action == Action::\"artifact::read\", resource is Artifact);"
    "service-projects"  = "permit (principal == Service::\"svc:cicada\", action == Action::\"project::create\", resource is Project);"
    # Cicada's chart lets it cancel runs of the workflows in that chart. Release
    # 0fe2f793 dropped `cicada-release`, so runs started before it could no longer
    # be stopped when their swarm closed. Remove this once none of them is left.
    "service-retired-workflow-runs" = "permit (principal == Service::\"svc:cicada\", action in [Action::\"workflow::read\", Action::\"workflow::cancel\"], resource is WorkflowRun) when { resource in Workflow::\"cicada-release\" };"
  }
}

resource "kubectl_manifest" "daimyo_cicada_policy" {
  for_each = {
    for pair in setproduct(local.daimyo_cicada_orgs, keys(local.daimyo_cicada_policies)) :
    "${pair[0]}/${pair[1]}" => { org = pair[0], name = pair[1], text = local.daimyo_cicada_policies[pair[1]] }
  }
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.value.name
      namespace = "org-${each.value.org}"
      labels    = local.daimyo_cr_labels
    }
    spec = { text = each.value.text }
  })
}

# `model-allowlist`: a live Agent whose model grant is the set API-managed
# Cicada agents may grant (daimyo-api managed.rs unions spec.grants[].model.models
# over the org's live Agents), in every Cicada org. Never invoked.
resource "kubectl_manifest" "daimyo_cicada_model_allowlist" {
  for_each   = toset(local.daimyo_cicada_orgs)
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "model-allowlist"
      namespace = "org-${each.key}"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = each.key
      description = "Exists only so API-managed Cicada agents may grant these models. Never invoked."
      harness = {
        kind  = "omp"
        model = "moira/strong"
        tools = {}
      }
      grants = [
        { name = "models", model = { models = ["moira/frontier", "moira/strong", "moira/balanced", "moira/flash", "moira/cyber"], budgetUsd = 1 } },
      ]
    }
  })
}

# Skills Cicada's API-managed writers load (cicada.tf `[agents] skills`).
# security-audit is Cloudflare's skill, vendored unmodified at
# c1c8a8c1471069fb0e188eeaff69b8e8db6564a8 under cicada-skills/ (MIT; the
# validators' own tests left out). Versions are append-only (daimyo P2): to
# change the files, add version 2 next to 1 and bump the version Cicada pins.
resource "kubectl_manifest" "daimyo_cicada_skills" {
  for_each   = toset(local.daimyo_cicada_orgs)
  depends_on = [kubectl_manifest.daimyo_project]
  # ~300 KB: over the 256 KB last-applied annotation client-side apply keeps.
  server_side_apply = true
  force_conflicts   = true

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "ConfigBundle"
    metadata = {
      name      = "cicada-skills"
      namespace = "org-${each.key}"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      versions = [{
        version = 1
        contents = {
          files = {
            for f in fileset("${path.module}/cicada-skills", "**") :
            "skills/${f}" => file("${path.module}/cicada-skills/${f}")
          }
        }
      }]
    }
  })
}

# Cicada's ci_exec sandboxes (each repository workflow's `[ci]
# sandbox_class`). Each repository owns its image: its pipeline publishes
# `<repo>/ci:<commit sha>`, and Cicada names the digest per sandbox (daimyo
# 8ecf6f4 `imageRepository`; Cicada decision 57). A class holds only the
# allowed image repository and the size, against the task namespace's
# sandbox-large quota. Classes are shared, one per kind of sandbox (Cicada
# decision 123), and exist in every Cicada org: an `imageRepository` ending
# in `/` admits every repository under that path, so a new repository in
# group `seven30` or `so` names its group's class and needs nothing here.
resource "kubectl_manifest" "daimyo_cicada_sandbox_class" {
  for_each = {
    for pair in setproduct(local.daimyo_cicada_orgs, keys(local.daimyo_cicada_sandbox_classes)) :
    "${pair[0]}/${pair[1]}" => merge(local.daimyo_cicada_sandbox_classes[pair[1]], { org = pair[0], name = pair[1] })
  }
  depends_on = [kubectl_manifest.daimyo_project, kubectl_manifest.daimyo_sandboxclass_crd]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "SandboxClass"
    metadata = {
      name      = each.value.name
      namespace = "org-${each.value.org}"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      imageRepository = each.value.image_repository
      resources       = each.value.resources
      defaultTtl      = "8h"
      maxTtl          = "24h"
    }
  })
}

locals {
  # Shared by every repository of a group (Cicada decision 123): an
  # `imageRepository` ending in `/` admits each repository's own per-commit
  # image under it. A building sandbox measured ~1.5 CPU and ~0.5Gi and near
  # zero between ci_exec calls (molecule, 2026-10-29), so `requests` is what
  # is reserved and the limits are what a build may burst to; limits stay at
  # 3 CPU against the task namespaces' quotas (sandbox-large in seven30-tasks,
  # sandbox-dev in personal-tasks), and the
  # workspace is daimyo's 20Gi maximum. A repository outside group `so` is
  # shared with `so` as Maintainer so Cicada's group tokens reach it.
  daimyo_cicada_sandbox_classes = {
    # Every seven30 repository: bun apps, Playwright Chromium for e2e.
    seven30 = {
      image_repository = "registry.gitlab.home.shdr.ch/seven30/"
      resources        = { cpu = "3", memory = "4Gi", workspace = "20Gi", requests = { cpu = "1", memory = "1Gi" } }
    }
    # Every so repository, light or heavy (cicada's cargo with Postgres and
    # NATS, molecule's wasmtime): 1Gi reserved, bursting to 8Gi.
    so = {
      image_repository = "registry.gitlab.home.shdr.ch/so/"
      resources        = { cpu = "3", memory = "8Gi", workspace = "20Gi", requests = { cpu = "1", memory = "1Gi" } }
    }
  }
}

# Org `personal`: Nix-based personal development sandbox (`so/dev-sandbox`).
# Low reservations (500m / 1Gi) with burst headroom up to 4 CPU / 8Gi and a
# 20Gi workspace; pulls Nix packages through in-cluster ncps and Attic.
resource "kubectl_manifest" "daimyo_personal_dev_sandbox_class" {
  depends_on = [kubectl_manifest.daimyo_project, kubectl_manifest.daimyo_sandboxclass_crd]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "SandboxClass"
    metadata = {
      name      = "dev"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      image = local.daimyo_dev_sandbox_image
      resources = {
        cpu       = "4"
        memory    = "8Gi"
        workspace = "20Gi"
        requests  = { cpu = "500m", memory = "1Gi" }
      }
      defaultTtl = "8h"
      maxTtl     = "24h"
    }
  })
}

# Retain the standalone template for explicit SandboxClaims. Daimyo launches
# personal/dev pods directly and keeps no idle replicas.
resource "kubectl_manifest" "daimyo_personal_dev_sandbox_template" {
  depends_on = [
    kubernetes_secret_v1.daimyo_tasks_registry,
    kubernetes_manifest.daimyo_sandbox_egress_deny,
  ]

  yaml_body = yamlencode({
    apiVersion = "extensions.agents.x-k8s.io/v1alpha1"
    kind       = "SandboxTemplate"
    metadata = {
      name      = "dev-sandbox"
      namespace = local.namespaces["personal-tasks"]
      labels    = local.daimyo_labels
    }
    spec = {
      podTemplate = {
        metadata = {
          labels = {
            "daimyo.shdr.ch/org"     = "personal"
            "daimyo.shdr.ch/sandbox" = "warmpool"
          }
        }
        spec = {
          runtimeClassName             = "kata-reclaim"
          restartPolicy                = "Never"
          automountServiceAccountToken = false
          serviceAccountName           = ""
          imagePullSecrets = [{
            name = kubernetes_secret_v1.daimyo_tasks_registry["personal"].metadata[0].name
          }]
          securityContext = {
            runAsNonRoot = true
            runAsUser    = 10001
            runAsGroup   = 10001
            fsGroup      = 10001
            seccompProfile = {
              type = "RuntimeDefault"
            }
          }
          containers = [{
            name            = "sandbox"
            image           = local.daimyo_dev_sandbox_image
            imagePullPolicy = "IfNotPresent"
            command         = ["sleep", "infinity"]
            securityContext = {
              runAsNonRoot             = true
              runAsUser                = 10001
              runAsGroup               = 10001
              allowPrivilegeEscalation = false
              capabilities = {
                drop = ["ALL"]
              }
              seccompProfile = {
                type = "RuntimeDefault"
              }
            }
            resources = {
              requests = {
                cpu    = "500m"
                memory = "1Gi"
              }
              limits = {
                cpu    = "4"
                memory = "8Gi"
              }
            }
            volumeMounts = [{
              name      = "workspace"
              mountPath = "/workspace"
            }]
          }]
          volumes = [{
            name = "workspace"
            emptyDir = {
              sizeLimit = "20Gi"
            }
          }]
        }
      }
    }
  })
}

# Org `personal`: human users may create sandboxes from org-personal classes
# (e.g. `dev`) and use/delete the sandboxes they own (`resource.owner ==
# principal.sub`). One Cedar statement per Policy CR.
resource "kubectl_manifest" "daimyo_personal_user_sandbox_policy" {
  for_each = {
    "user-sandbox-create" = "permit (principal is User, action == Action::\"sandbox::create\", resource is SandboxClass) when { resource.org == \"personal\" };"
    "user-sandbox-use"    = "permit (principal is User, action in [Action::\"sandbox::use\", Action::\"sandbox::delete\"], resource is Sandbox) when { resource.owner == principal.sub };"
  }
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = each.key
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = { text = each.value }
  })
}

# Org `personal`: a user decides the approvals he is an assignee of. The
# baseline only forbids non-assignees and grants read (daimyo baseline.cedar),
# so without this even the session's own user gets 403. Orion resolves tool
# approvals with his exchanged token from the thread's approval card.
resource "kubectl_manifest" "daimyo_personal_approval_policy" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "approval-assignee"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "permit (principal is User, action in [Action::\"approval::read\", Action::\"approval::resolve\"], resource is Approval) when { resource.assignees.contains(principal.name) || principal.groups.containsAny(resource.assignees) };"
    }
  })
}

# Org `seven30`: allow org users to read and resolve approvals assigned to
# them (or unassigned Cicada swarm-machine approvals such as design_pause /
# design_review). Baseline forbid still blocks resolving another user's
# explicitly assigned approval.
resource "kubectl_manifest" "daimyo_seven30_approval_policy" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "approval-assignee"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "permit (principal is User, action in [Action::\"approval::read\", Action::\"approval::resolve\"], resource is Approval) when { resource.org == \"seven30\" && (resource.assignees.isEmpty() || resource.assignees.contains(principal.name) || principal.groups.containsAny(resource.assignees)) };"
    }
  })
}

# Orgs Cicada works in (daimyo_cicada_orgs): allow the operator (`user:shdrch`)
# to read, use (which Daimyo also checks on `task::cancel` for session turn
# tasks), and close sessions in the org so wedged service-owned sessions (such
# as Cicada swarm builders owned by `svc:cicada`) can be inspected or unstuck
# via `daimyoctl`.
resource "kubectl_manifest" "daimyo_operator_session_policy" {
  for_each   = toset(local.daimyo_cicada_orgs)
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "operator-sessions"
      namespace = "org-${each.key}"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "permit (principal == User::\"user:shdrch\", action in [Action::\"session::read\", Action::\"session::use\", Action::\"session::close\"], resource is Session) when { resource.org == \"${each.key}\" };"
    }
  })
}

# Org `personal`: Orion's service identity (Service `svc:orion`) manages its
# own `orion-*` schedules, invokes only its runner and feed card operations,
# and reads and lists those agents' tasks (listing needs agent::read on the
# filtered agent). The forbid confines everything else, including the
# baseline's broad Service grants (agent::read on any other agent,
# task::cancel, session::create, ...), since a forbid overrides any permit.
resource "kubectl_manifest" "daimyo_orion_service_policy" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "orion-service"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = <<-CEDAR
        permit (principal == Service::"svc:orion", action in [Action::"schedule::create", Action::"schedule::update", Action::"schedule::delete", Action::"schedule::read", Action::"schedule::pause", Action::"schedule::resume", Action::"schedule::run"], resource is Schedule)
        when { resource.org == "personal" && resource.project == "personal" && resource.name like "orion-*" };

        permit (principal == Service::"svc:orion", action == Action::"agent::invoke", resource is Operation)
        when { resource.org == "personal" && resource in Project::"personal" && (resource.call == "orion-runner.run" || resource.call == "orion-feed.cards" || (resource.agent like "orion-feed-*" && resource.name == "cards")) };

        permit (principal == Service::"svc:orion", action == Action::"task::read", resource is Task)
        when { resource.org == "personal" && (resource.agent_home == "agents/orion-runner/home/" || resource.agent_home == "agents/orion-feed/home/" || resource.agent_home like "agents/orion-feed-*/home/") };

        permit (principal == Service::"svc:orion", action == Action::"agent::read", resource is Agent)
        when { resource.org == "personal" && resource in Project::"personal" && (resource.name == "orion-runner" || resource.name == "orion-feed" || resource.name like "orion-feed-*") };

        forbid (principal == Service::"svc:orion", action, resource)
        unless {
          (resource is Schedule && action in [Action::"schedule::create", Action::"schedule::update", Action::"schedule::delete", Action::"schedule::read", Action::"schedule::pause", Action::"schedule::resume", Action::"schedule::run"] && resource.org == "personal" && resource.project == "personal" && resource.name like "orion-*") ||
          (resource is Operation && action == Action::"agent::invoke" && resource.org == "personal" && resource in Project::"personal" && (resource.call == "orion-runner.run" || resource.call == "orion-feed.cards" || (resource.agent like "orion-feed-*" && resource.name == "cards"))) ||
          (resource is Task && action == Action::"task::read" && resource.org == "personal" && (resource.agent_home == "agents/orion-runner/home/" || resource.agent_home == "agents/orion-feed/home/" || resource.agent_home like "agents/orion-feed-*/home/")) ||
          (resource is Agent && action == Action::"agent::read" && resource.org == "personal" && resource in Project::"personal" && (resource.name == "orion-runner" || resource.name == "orion-feed" || resource.name like "orion-feed-*"))
        };
      CEDAR
    }
  })
}

# Org `personal`: Meridian's client-credentials identity (`svc:meridian-exchange`)
# authenticates only to fetch MCP capability/tool discovery (`server/discover` and
# `tools/list`, which do not run Cedar authorization). Forbid every Cedar action
# so it overrides the baseline's Service default permits; real tool/task/event
# calls always arrive with the caller's exchanged user token (`user:shdrch`).
resource "kubectl_manifest" "daimyo_meridian_service_policy" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "meridian-service"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "forbid (principal == Service::\"svc:meridian-exchange\", action, resource);"
    }
  })
}

# RETIRED: Cicada is now multi-org (`personal` + `seven30`), so `svc:foundry-cicada`
# is no longer admitted to org `personal`. Retained temporarily for patch-mode
# apply compatibility; remove via `yuba reconcile`.
resource "kubectl_manifest" "daimyo_foundry_cicada_service_policy" {
  depends_on = [kubectl_manifest.daimyo_org]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Policy"
    metadata = {
      name      = "foundry-cicada-service"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      text = "forbid (principal == Service::\"svc:foundry-cicada\", action, resource);"
    }
  })
}

# The person's own memory, read-only, for the personal agents besides Orion
# (Orion attaches it read-write when it creates each session): store
# `personal-shdrch`, shdrch's own store (SPEC-0004; made from the old
# `personal` store's `users/shdrch` namespace by `daimyoctl memory
# split-users`). An agent spec has no per-user mount any more, and a caller
# cannot yet pass its stores on to an agent it calls, so these agents name
# the one person's store directly. That is right only while org `personal` is
# shdrch's alone (its issuer requires preferred_username shdrch). An agent
# that mounts it starts every turn with the list of its files and their
# dates, and its conversations are among those the nightly upkeep dream
# reads. `rogue` does not mount it: its model is a third-party uncensored
# route, and a personal store is not sent to one.
locals {
  daimyo_personal_memory_read = [{
    store        = "personal-shdrch"
    access       = "read"
    instructions = "What is known about the person you are working for: who they are, their people, plans, preferences and decisions. Open the file that fits before you ask them for a personal fact or assume one."
  }]
}

# `frontend`: builds web apps and checks them in a real browser. Its dev
# server runs on the task's localhost; the `browser` grant is Deskplane's MCP
# as this task (a task token Deskplane trusts, deskplane.tf
# deskplane_workload_issuers), and the `browser-tunnel` grant lets that
# browser load the task's localhost (§9.5) with no inbound path to the pod.
# The session is watchable live at the navigate result's watch_url. `pop`
# publishes previews via a task token with aud `pop`.
resource "kubectl_manifest" "daimyo_frontend_agent" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "frontend"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "personal"
      description = "Builds web apps and checks them in a real browser while it works."
      harness = {
        kind         = "claude-code"
        model        = "moira/balanced"
        systemPrompt = <<-EOT
          You build web front ends. Work in $DAIMYO_WORKSPACE. Run the dev
          server in the background on localhost (for Vite: npx vite --port
          5173). Look at your work in the browser: navigate to
          http://localhost:<port>/ (that browser reaches your localhost),
          take a screenshot, and fix what looks wrong; repeat after changes
          (the dev server's live reload updates the page, so you rarely need
          to navigate again). Report the watch_url the browser tools return
          so the user can watch. Publish a preview with the pop tools only
          when asked.
        EOT
        tools        = { bash = true, files = true, web = false }
        maxTurns     = 200
      }
      resources  = { cpu = "2", memory = "4Gi", workspace = "4Gi" }
      operations = [{ name = "ask", deadline = "2h" }]
      grants = [
        { name = "models", model = { models = ["moira/balanced"], budgetUsd = 5 } },
        {
          name = "browser"
          mcp = {
            url  = "http://deskplane-mcp.deskplane.svc:8100/mcp"
            auth = { taskToken = { audience = "deskplane" } }
            tools = [
              "navigate", "screenshot", "click", "double_click", "move", "drag",
              "type_text", "key", "scroll", "wait", "watch_link",
            ]
          }
        },
        {
          name = "browser-tunnel"
          tunnel = {
            url  = "wss://${local.deskplane_host}/api/tunnel"
            auth = { taskToken = { audience = "deskplane" } }
          }
        },
        {
          name = "pop"
          mcp = {
            url  = "https://pop.home.shdr.ch/mcp/aether"
            auth = { taskToken = { audience = "pop" } }
            tools = [
              "projects_list", "deploys_list", "deploy_get", "aliases_list",
              "deploy_begin", "deploy_files", "deploy_finalize",
              { name = "project_create", policy = "ask" },
              { name = "alias_set", policy = "ask" },
              { name = "alias_rollback", policy = "ask" },
            ]
          }
        },
      ]
      memory    = local.daimyo_personal_memory_read
      sessions  = { enabled = true }
      endpoints = { stable = { revision = "latest" } }
    }
  })
}

# Personal Google Antigravity CLI credential store (ReadWriteMany CephFS PVC,
# personal-tasks namespace ONLY). Populated once via `agy login --no-browser`
# and mounted read-only at `/mnt/agy-auth` by personal-org `agy` agents.
resource "kubernetes_persistent_volume_claim_v1" "daimyo_personal_agy_auth" {
  depends_on = [helm_release.daimyo]

  metadata {
    name      = "agy-auth"
    namespace = local.namespaces["personal-tasks"]
    labels    = local.daimyo_labels
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = "cephfs"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
}

# Personal-org Antigravity CLI builder agent (`gemini-helium-high`, personal
# subscription only; never routed through LiteLLM or shared with seven30).
resource "kubectl_manifest" "daimyo_agy_builder_agent" {
  depends_on = [
    kubectl_manifest.daimyo_project,
    kubectl_manifest.daimyo_agent_crd,
    kubernetes_persistent_volume_claim_v1.daimyo_personal_agy_auth,
  ]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "agy-builder"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "personal"
      description = "Personal Antigravity CLI builder running Gemini Helium."
      harness = {
        kind            = "agy"
        model           = "gemini-helium-high"
        reasoningEffort = "high"
        tools           = { bash = true, files = true, web = false }
        maxTurns        = 200
      }
      resources = {
        cpu       = "2"
        memory    = "4Gi"
        requests  = { cpu = "250m", memory = "512Mi" }
        workspace = "8Gi"
      }
      mounts = [
        {
          name     = "agy-auth"
          claim    = kubernetes_persistent_volume_claim_v1.daimyo_personal_agy_auth.metadata[0].name
          readOnly = true
        },
      ]
      operations = [{ name = "chat", deadline = "2h" }]
      sessions   = { enabled = true }
      endpoints  = { stable = { revision = "latest" } }
    }
  })
}

# Operator Google Antigravity CLI credential store for org-seven30
# (ReadWriteMany CephFS PVC in seven30-tasks; operator is the sole developer).
resource "kubernetes_persistent_volume_claim_v1" "daimyo_seven30_agy_auth" {
  depends_on = [helm_release.daimyo]

  metadata {
    name      = "agy-auth"
    namespace = local.namespaces["seven30-tasks"]
    labels    = local.daimyo_labels
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = "cephfs"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
}

# Seven30-org Antigravity CLI builder agent (`gemini-helium-high`, operator's
# personal subscription; never routed through LiteLLM).
resource "kubectl_manifest" "daimyo_seven30_agy_builder_agent" {
  depends_on = [
    kubectl_manifest.daimyo_project,
    kubectl_manifest.daimyo_agent_crd,
    kubernetes_persistent_volume_claim_v1.daimyo_seven30_agy_auth,
  ]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "agy-builder"
      namespace = "org-seven30"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "seven30"
      description = "Seven30 Antigravity CLI builder running Gemini Helium."
      harness = {
        kind            = "agy"
        model           = "gemini-helium-high"
        reasoningEffort = "high"
        tools           = { bash = true, files = true, web = false }
        maxTurns        = 200
      }
      resources = {
        cpu       = "2"
        memory    = "4Gi"
        requests  = { cpu = "250m", memory = "512Mi" }
        workspace = "8Gi"
      }
      mounts = [
        {
          name     = "agy-auth"
          claim    = kubernetes_persistent_volume_claim_v1.daimyo_seven30_agy_auth.metadata[0].name
          readOnly = true
        },
      ]
      operations = [{ name = "chat", deadline = "2h" }]
      sessions   = { enabled = true }
      endpoints  = { stable = { revision = "latest" } }
    }
  })
}

# `notes`: the M6 sessions agent Open WebUI reaches through the Daimyo MCP
# connection (openwebui.tf). Image agents need a passing attestation for the
# digest in the org before the revision goes Ready (POST
# /v1/orgs/personal/attestations as an org user; `daimyoctl conformance
# <image> --agent <cr> --attest --org personal` runs the kit and posts it).
# Image fd7ec0f (pipeline 6857): the Python SDK waits for its local journal
# calls (no 5 s read timeout), so a turn after restoring a large workspace
# no longer fails; attested for personal 2026-10-14.
resource "kubectl_manifest" "daimyo_notes_agent" {
  depends_on = [kubectl_manifest.daimyo_project]

  yaml_body = yamlencode({
    apiVersion = "daimyo.shdr.ch/v1alpha1"
    kind       = "Agent"
    metadata = {
      name      = "notes"
      namespace = "org-personal"
      labels    = local.daimyo_cr_labels
    }
    spec = {
      project     = "personal"
      description = "Keeps a running notes file across a session and recalls earlier turns."
      contract    = "v1"
      image       = "registry.gitlab.home.shdr.ch/so/daimyo/notes-agent@${local.daimyo_notes_agent_digest}"
      resources   = { cpu = "250m", memory = "256Mi", workspace = "512Mi" }
      operations = [{
        name        = "note"
        inputSchema = { type = "object" }
        outputSchema = {
          type     = "object"
          required = ["notes", "count"]
          properties = {
            notes    = { type = "array", items = { type = "string" } }
            count    = { type = "integer" }
            answer   = { type = "string" }
            recorded = { type = "string" }
          }
        }
      }]
      endpoints = { stable = { revision = "latest" } }
      sessions  = { enabled = true, idleTtl = "10m", maxLifetime = "7d" }
    }
  })
}

# Deskplane's chart policy (deskplane-mcp-ingress, from helm_release.deskplane
# mcp.ingressFrom) admits only serve, LiteLLM and the collector to MCP :8100.
# NetworkPolicies are additive: this admits the task pods of
# local.daimyo_deskplane_orgs (e.g. `web`/`browser` grants and the qa campaign)
# and Daimyo's molecule runners, which serve MCP grants of `harness.kind:
# molecule` agents (orion-molecule's `web`/`devices`) from daimyo-system,
# without rolling the Deskplane release. No
# depends_on: the release already exists, and referencing it would pull its
# dependency chain into every targeted plan of this policy.
resource "kubernetes_manifest" "deskplane_mcp_daimyo_ingress" {
  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "deskplane-mcp-daimyo-ingress"
      namespace = local.deskplane_namespace
      labels    = local.daimyo_labels
    }
    spec = {
      podSelector = {
        matchLabels = {
          "app.kubernetes.io/name"      = "deskplane"
          "app.kubernetes.io/component" = "mcp"
        }
      }
      policyTypes = ["Ingress"]
      ingress = [{
        from = concat(
          [for org in local.daimyo_deskplane_orgs : {
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "${org}-tasks" } }
          }],
          [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.daimyo_ns } }
            podSelector = { matchLabels = {
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "molecule"
            } }
          }],
        )
        ports = [{ protocol = "TCP", port = 8100 }]
      }]
    }
  }
}

# Migrations run in the chart's pre-install/pre-upgrade hook (see
# migrate.enabled above and the daimyo repo's docs/ops/upgrades.md).
# Migrations are forward-only: an older server cannot run on a newer schema.

# Keep the API deny separate: Cilium deny rules override every allow rule.
# NotIn also selects pods without the grant label, including sandboxes.
resource "kubernetes_manifest" "daimyo_tasks_kubernetes_deny" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-tasks-kubernetes-deny"
      namespace = "${each.key}-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchExpressions = [{
          key      = "daimyo.shdr.ch/kubernetes"
          operator = "NotIn"
          values   = ["true"]
        }]
      }
      egressDeny = [{ toEntities = ["kube-apiserver"] }]
    }
  }
}

resource "kubernetes_manifest" "daimyo_tasks_kubernetes_allow" {
  for_each   = local.daimyo_orgs
  depends_on = [helm_release.daimyo]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-tasks-kubernetes-allow"
      namespace = "${each.key}-tasks"
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = { "daimyo.shdr.ch/kubernetes" = "true" }
      }
      egress = [{ toEntities = ["kube-apiserver"] }]
    }
  }
}

resource "kubernetes_service_account_v1" "daimyo_personal_dev" {
  metadata {
    name      = "dev"
    namespace = local.namespaces["personal-tasks"]
  }
  automount_service_account_token = false
}

resource "kubernetes_cluster_role_binding_v1" "daimyo_personal_dev_view" {
  metadata {
    name = "daimyo-personal-dev-view"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "view"
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.daimyo_personal_dev.metadata[0].name
    namespace = local.namespaces["personal-tasks"]
  }
}

resource "kubernetes_cluster_role_v1" "daimyo_cluster_read" {
  metadata {
    name = "cluster-read"
  }
  rule {
    api_groups = [""]
    resources  = ["nodes", "persistentvolumes"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["storage.k8s.io"]
    resources  = ["storageclasses"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["apiextensions.k8s.io"]
    resources  = ["customresourcedefinitions"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["networking.k8s.io"]
    resources  = ["ingressclasses"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["scheduling.k8s.io"]
    resources  = ["priorityclasses"]
    verbs      = ["get", "list", "watch"]
  }
  # Trivy report CRDs: read-only.
  rule {
    api_groups = ["aquasecurity.github.io"]
    resources  = ["vulnerabilityreports", "configauditreports", "exposedsecretreports"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["cilium.io"]
    resources  = ["ciliumnetworkpolicies", "ciliumclusterwidenetworkpolicies", "tracingpolicies"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["snapshot.storage.k8s.io"]
    resources  = ["volumesnapshots", "volumesnapshotcontents", "volumesnapshotclasses"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = ["cert-manager.io"]
    resources  = ["certificates", "certificaterequests", "issuers", "clusterissuers"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "daimyo_personal_dev_cluster_read" {
  metadata {
    name = "daimyo-personal-dev-cluster-read"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.daimyo_cluster_read.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.daimyo_personal_dev.metadata[0].name
    namespace = local.namespaces["personal-tasks"]
  }
}

resource "kubernetes_role_v1" "daimyo_personal_token_request" {
  metadata {
    name      = "daimyo-token-request"
    namespace = local.namespaces["personal-tasks"]
  }
  rule {
    api_groups     = [""]
    resources      = ["serviceaccounts/token"]
    resource_names = [kubernetes_service_account_v1.daimyo_personal_dev.metadata[0].name]
    verbs          = ["create"]
  }
}

resource "kubernetes_role_binding_v1" "daimyo_personal_token_request" {
  metadata {
    name      = "daimyo-token-request"
    namespace = local.namespaces["personal-tasks"]
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.daimyo_personal_token_request.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "daimyo-server"
    namespace = local.daimyo_ns
  }
}

# --- Isolated Conformance-Kit Namespace & CI Attestation RBAC ---------------------
# Lets unprivileged GitLab CI jobs run `daimyoctl conformance --runtime kubernetes`
# against a dedicated zero-egress Kata sandbox namespace (`daimyo-conformance`),
# replacing nested privileged Podman (`--runtime docker`) with zero access to
# live `<org>-tasks` namespaces or production secrets.

resource "kubernetes_secret_v1" "daimyo_conformance_registry" {

  metadata {
    name      = "daimyo-gitlab-registry"
    namespace = local.namespaces["daimyo-conformance"]
    labels    = local.daimyo_labels
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.daimyo_registry_host) = {
          username = local.secrets["gitlab.registry_pull_user"]
          password = local.secrets["gitlab.registry_pull_token"]
          auth     = base64encode("${local.secrets["gitlab.registry_pull_user"]}:${local.secrets["gitlab.registry_pull_token"]}")
        }
      }
    })
  }
}

resource "kubernetes_service_account_v1" "daimyo_conformance_ci" {

  metadata {
    name      = "daimyo-conformance-ci"
    namespace = local.namespaces["gitlab-runner"]
    labels    = local.daimyo_labels
  }
}

resource "kubernetes_role_v1" "daimyo_conformance" {

  metadata {
    name      = "daimyo-conformance"
    namespace = local.namespaces["daimyo-conformance"]
    labels    = local.daimyo_labels
  }

  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create", "get", "list", "watch", "delete"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create", "get"]
  }

  rule {
    api_groups = [""]
    resources  = ["pods/log"]
    verbs      = ["get"]
  }

  rule {
    api_groups = [""]
    resources  = ["configmaps"]
    verbs      = ["create", "get", "list", "delete"]
  }
}

resource "kubernetes_role_binding_v1" "daimyo_conformance_ci" {
  depends_on = [
    kubernetes_role_v1.daimyo_conformance,
    kubernetes_service_account_v1.daimyo_conformance_ci,
  ]

  metadata {
    name      = "daimyo-conformance-ci"
    namespace = local.namespaces["daimyo-conformance"]
    labels    = local.daimyo_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.daimyo_conformance.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.daimyo_conformance_ci.metadata[0].name
    namespace = local.namespaces["gitlab-runner"]
  }
}

resource "kubernetes_manifest" "daimyo_conformance_network_policy" {

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "daimyo-conformance-policy"
      namespace = local.namespaces["daimyo-conformance"]
      labels    = local.daimyo_labels
    }
    spec = {
      endpointSelector = {}
      # Conformance pods talk only to their in-pod `daimyo-sidecar conformance`
      # on loopback (127.0.0.1:15001/15003); deny all egress and admit ingress
      # on :8080 strictly from conformance-kit CI pods in gitlab-runner.
      enableDefaultDeny = {
        egress  = true
        ingress = true
      }
      ingress = [
        {
          fromEndpoints = [{
            matchLabels = {
              "daimyo.shdr.ch/conformance-kit" = "true"
              "io.kubernetes.pod.namespace"    = local.namespaces["gitlab-runner"]
            }
          }]
          toPorts = [{ ports = [{ port = "8080", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
