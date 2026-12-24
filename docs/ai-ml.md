# AI/ML

GPU-accelerated inference runs on **Talos Kubernetes**. Most shared AI workloads, including SnapOtter's file-processing AI tools, use `talos-neo` (RTX Pro 6000 Blackwell).

## Kubernetes GPU stack

The default local text model is `aether/mistral-5-nano` (low reasoning effort).
Use `aether/mistral-5-nano:think` for high effort. Both share a single 262,144-token
slot. The deployed weights are the OpenUncensored Nano revision `ebe02149`.
The [conversion job](../tofu/k8s-apps/nano.tf) builds the CUDA server and GGUF on
the model volume. On a fresh volume, check that the job has completed and its
`ready` file exists before starting the [proxy](../tofu/k8s-apps/llama_swap.tf).

Orion Local uses the high-effort route. Orion image captions and dedicated
vision clients use `aether/qwen4-35b-a3b`. Switching between these models
requires a cold load. Embeddings, reranking, and ASR can stay resident.

| Workload    | Role                                      | Terraform / notes |
| ----------- | ----------------------------------------- | ----------------- |
| llama-swap  | Local GGUF inference (`aether/*` models)  | `tofu/home/kubernetes/llama_swap.tf` |
| ComfyUI     | Stable Diffusion workflows                | `tofu/home/kubernetes/comfyui.tf` |
| JupyterLab  | Notebooks (OpenWebUI code execution)      | `tofu/home/kubernetes/jupyter.tf` |
| Speech      | STT/TTS (Qwen3-ASR + Qwen3-TTS via audio.cpp under llama-swap) | `tofu/home/kubernetes/llama_swap.tf` |
| OpenWebUI   | Chat UI                                   | `tofu/home/kubernetes/openwebui.tf` |
| SnapOtter   | File-processing AI tools                  | `tofu/home/kubernetes/snapotter.tf` |

Model weights and ComfyUI state live on the **local NVMe** PV mounted on `talos-neo` (`gpu_model_storage.tf`).
`llama-swap`, ComfyUI, and JupyterLab are explicitly pinned to `talos-neo`
with `local.gpu_neo_node_selector`; they still require the NVIDIA Talos
extension selector in addition to the hostname.

A display server on the `talos-neo` GPU must run with the NVIDIA X driver's
watchdog off. Any running X server, such as the game server's
`steam-headless` Xorg, sets the card to `Display Active`, and with the
driver's default `Option "Interactive"` (on) the watchdog kills long compute
kernels with `NVRM: Xid 8` and `CUDA error: the launch timed out and was
terminated`, which kills the llama-server. From 2026-09-25, when Inquest sent
its long Holmes prompts to `qwen3.8-27b`, this caused about 40–110 crashes a
day, and `game-server` was held at `replicas = 0` from 2026-09-30.
`game_server.tf` now installs `xorg-noninteractive.sh` as a steam-headless
user init script, which adds `Option "Interactive" "False"` to the generated
`xorg.conf` before Xorg starts. On 2026-10-12, with `game-server` running
and Xorg logging that option, three 46.8k-token prompts to
`qwen3.8-flash-next` produced no Xid and no llama-swap restart. The fix is
tied to the pinned `debian-1.0.3` steam-headless image layout; upstream's 2.x
line uses a different init and needs the hook re-done.

Speech (STT/TTS) is served by `audiocpp_server` spawned as llama-swap child
processes: an init container copies the official audio.cpp image's binaries
onto the GPU PV, GGUF packages live under `llama-swap/models/audiocpp/models/`,
and TTS voices are wav + transcript pairs in `.../audiocpp/voices/` selected via
the OpenAI `voice` field. The former Speaches deployment is decommissioned.

SnapOtter uses a Ceph RBD PVC for app data and its AI cache, requests one `nvidia.com/gpu`, uses the `nvidia` runtime class, and pins to `talos-neo` with `local.snapotter_gpu_node_selector`. `SNAPOTTER_GPU=true` keeps rembg/ONNX background-removal models on CUDA; the older `talos-smith` GTX 1660 Super placement could not reliably run the BiRefNet ONNX models through CUDA.

Image generation features (SDXL, Flux, Qwen-Image, ControlNet, LoRAs, etc.) follow upstream ComfyUI; manage models on the GPU PV / ComfyUI paths.

**Not migrated to K8s in-repo:** SwarmUI and ClearML previously ran on the GPU VM; Caddy routes for those hostnames were removed. Re-introduce them when/if you deploy replacements.

## AI Tool Stack (K8s)

LiteLLM, chat, search, crawl, and GPU services are reached via the cluster Gateway. The old **ai-tool-stack** VM has been removed.

| Component | Purpose                           |
| --------- | --------------------------------- |
| LiteLLM   | LLM gateway and proxy             |
| OpenWebUI | Chat UI (K8s)                     |
| SearXNG   | Metasearch (K8s)                  |
| Deskplane | Browser sessions; web search, scrape, crawl MCP (K8s) |

### LiteLLM

Unified OpenAI-compatible API: local models via **llama-swap**, embeddings +
reranker on the same credential, cloud providers, and MCP tools.

The `litellm` Deployment (one replica) rolls out with `RollingUpdate`
(`maxSurge` 1, `maxUnavailable` 0): the new pod starts beside the old one,
which keeps serving until the new pod is ready. A required pod affinity to
`app=litellm` on `kubernetes.io/hostname` keeps the new pod on the old pod's
node, so both can mount the RWO `litellm-chatgpt-auth` volume. The first
rollout under it (2026-11-22) placed the new pod on `talos-neo` beside the old
one, and the old pod terminated only once the new one was 20/20 ready.
Before this the strategy was `Recreate`, and each rollout left the gateway
down for about two minutes.

LiteLLM's CNPG database volume is 200 GiB on `ceph-rbd`, declared in
`kubectl_manifest.litellm_cnpg_cluster` in `cnpg_adopted.tf`. The 2026-11-08
expansion from 80 GiB was applied through OpenTofu and completed with an
operator-approved resize of the operator-owned PVC after CNPG left it at
80 GiB. PostgreSQL recovered and LiteLLM readiness returned HTTP 200 with
`db: connected`.

At 2026-11-09 02:44 UTC, `LiteLLM_SpendLogs` allocated approximately 67 GiB
(65 GiB in TOAST storage), with another 11 GiB of WAL. A read-only query
found 888,382 rows dating back to October 9, including 618,371 older than
the configured seven-day retention period. Central logs for November 5–7
show the daily cleanup running but aborting after three failed 1,000-row
batches, deleting zero spend-log rows; PostgreSQL records DELETE statement
timeouts. The smaller tool-index cleanup succeeded. There was no persisted
`general_settings` override, and the proxy had not restarted since
November 3. Database unavailability also caused failures on November 8.
The shared SeaweedFS backup collection had no writable volumes, causing
WAL uploads to fail with S3 `PutObject InternalError`; that write path
recovered after the capacity change documented in [backups.md](backups.md).

An approved bounded probe committed deletion of the oldest 100 expired
spend-log rows using the composite `(request_id, "startTime")` key, a
15-second statement timeout and a 5-second lock timeout. The DELETE took
1.69 seconds and COMMIT another 1.13 seconds. The configured cleanup in
`litellm_config.yaml.tftpl` keeps seven-day retention, starts every 10
minutes, and uses 100-row batches, a 100-batch cap, a 10-minute run budget
and a 15-second batch timeout. The file renders through `litellm.tf`, whose
config hash rolls the proxy. `LITELLM_LOG=INFO` on the `litellm` container
makes successful cleanup runs visible in gateway logs. A merge to `main` by
Cicada, or an owner push or run of `main`, can apply `k8s-apps` through
`yuba-apply`. Each batch commits separately. Daily aggregates and keys are
outside this policy; no `VACUUM FULL` is used. Deleted space becomes reusable
through vacuum rather than immediately shrinking files.

The 2026-11-09 OpenTofu rollout completed with the earlier hourly interval
and five-minute run budget; the running container's config confirmed those
retention bounds and readiness returned HTTP 200 with `db: connected`. The
first hourly scheduled cleanup had not yet been observed at that rollout.

The expired backlog is not drained by the probe. Confirm scheduled runs
report positive spend-log deletion counts without aborting, keep readiness
at `db: connected`, and monitor the expired-row count over subsequent
hours. Catch-up duration depends on live delete and ingestion rates.

Cursor/Composer is gone: it was dropped from LiteLLM first, and the standalone
Composer deployment (`composer.home.shdr.ch`, a Grok bridge over Cursor) was
removed on 2026-10-15. The `composer-api` GitLab project stays because its
container registry hosts the open-design image.

Qwen Cloud provides the standalone `qwen-cloud/qwen4-max`,
`qwen-cloud/qwen3.8-max` and `qwen-cloud/qwen3.8-flash` models through Alibaba
MaaS. Qwen4-Max (added 2026-11-23) scores AA v5 43 and represents the Qwen
Cloud pool in `moira/strong` at xhigh; its plan rates are derived from PAYG
list prices, not measured. Inquest is configured to send Holmes investigations
to the local `aether/qwen3.8-flash-next:think`.

Holmes is paused (`replicas = 0` in `tofu/home/kubernetes/holmesgpt.tf`) since
2026-09-29. From 05:30Z that day, Inquest investigations sent 20–45
`qwen3.8-27b:think` requests per 30 minutes. That load held the llama-swap GPU
at its 300 W cap and 84–87 °C, and `GPU High Temperature` fired 81 times in
4 hours. While Holmes is paused, Inquest still creates and deduplicates
incident issues. Its `holmes` task soft-fails (`allowFailure: true` in
`../inquest/flows/process-alert.yaml.tftpl`), so incidents get no RCA note.
Restore `replicas` once that alert no longer routes to local-model RCA.

Kimi Coding exposes `kimi/k3` and `kimi/k3.1-pro` through the existing coding
subscription credential. K3.1 Pro advertises a 1,048,576-token context and
always thinks; accepted efforts are `low`, `high`, and `max`. Vision and a
function call at `max`, with `max_tokens: 131072`, passed on 2026-10-30.

ChatGPT subscription OAuth uses LiteLLM's native `chatgpt/` provider. Run
`nix develop --command task litellm:login:chatgpt` and complete the displayed
OpenAI device authorization. The dedicated `litellm-chatgpt-auth` Ceph RBD PVC
stores `/var/lib/litellm/chatgpt/auth.json`; LiteLLM updates it during token
refresh. The login task restricts the directory to `0700` and the file to
`0600`. Use a dedicated LiteLLM login rather than sharing a rotating refresh
token with desktop Codex or OMP. Direct OpenAI API-key access is no longer
configured in LiteLLM.

The subscription catalog exposes `chatgpt/gpt-6-astra`, `chatgpt/gpt-6.2-sol`,
`chatgpt/gpt-6.1-terra`, and `chatgpt/gpt-6-luna`. Deskplane's MCP uses
`moira/computer-use`, which prefers
`chatgpt/gpt-6.1-terra`, then `antigravity/gemini-4-hydrogen`, then local
`aether/qwen3.8-flash-next`, skipping exhausted providers. Its fail-open
deployment also uses Terra. The ChatGPT routes declare Responses mode, native
streaming and a conservative 272000-token input cap; LiteLLM 1.106's bundled
catalog lists GPT-6 with a larger limit than the Codex backend accepts.
Terra's subscription vision and function calling were verified 2026-10-29.
GPT-6.2 Sol replaced GPT-6.1 Sol on 2026-11-23 (GPT-6.1 Sol had replaced GPT-6
Sol on 2026-09-29); both reject `reasoning_effort` `none`/`minimal`.

The Deskplane virtual key permits the computer-use alias and each concrete
group member. Synchronize only that key's model grants with:

```bash
nix develop --command task ansible:playbook -- register_litellm_virtual_keys.yml --tags deskplane-models
```

Use list-form `input` for `/v1/responses`. Streaming and non-streaming Chat
Completions both work on LiteLLM 1.106 (verified 2026-10-13, including a
non-streaming tool call): 1.99 failed non-streaming calls with
`Unknown items in responses API response: []`, which is why Moira used to
mark `chatgpt/` `chat_requires_stream`. No paid API-key or OpenRouter fallback
is configured.

OpenWebUI's household model is `moira/strong` ("Family Assistant").
`DEFAULT_MODELS` selects it; the declared `openwebui_household_policy` Job
reconciles the existing persona, its read grants, the stored default, and
explicit old household selections in user preferences. The Job's SQL hash
changes its immutable name when the policy changes. It fails closed on an
ambiguous persona or conflicting model rather than replacing an unrelated
model. Chats, other models, capabilities and unrelated preferences remain
untouched. Its PostgreSQL role is the existing non-superuser `openwebui`.
The strong pool includes Muse Wonder Contributor, so Meta may train on
household chats routed there, as it could with the former frontier default.

Clinepass also exposes `clinepass/qwen3.8-max` and
`clinepass/muse-spark-1.3-contributor` as standalone provider pins.

Google Antigravity is exposed through the single-tenant bridge as
`antigravity/gemini-4-neon`, `antigravity/gemini-4-hydrogen`, and
`antigravity/gemini-4-argon`. The bridge translates OpenAI chat-completions
requests into turns of Google's official Antigravity ACP server (`agy`
1.5.2, pinned in the bridge image); it never calls the Antigravity backend
itself. Clients retain ownership of tool execution and follow-up results: a
client tool call is held open inside the ACP turn until the client's next
request returns the result. The server's native tools are disabled or refused.
Over ACP no Gemini 4 model advertised an xhigh tier on 2026-11-26, so xhigh runs
at high. Neon and Hydrogen were added and Gemini 3.8 Flash was
dropped on 2026-11-23. Neon and Hydrogen draw the shared Gemini 5h/weekly quota
that the bridge's `/usage` reports, so Moira ranks them: Neon xhigh represents
the pool in `moira/frontier` and Neon low in `moira/strong`, Hydrogen low in
`moira/flash`, and Hydrogen is the computer-use fallback. Argon remains
available only on the OMP keys, outside automatic tier routing. It draws a
separate weekly-only Argon quota on the Pro plan. The bridge's `/usage` does
not report that quota, so Moira does not rank Argon.

SuperGrok is exposed only as the subscription-backed
`supergrok/grok-4.7` pin. Stock LiteLLM uses the bridge's
`/v1/chat/completions` endpoint; the bridge translates native Responses
events and preserves tool calls and terminal failures. Native `/v1/responses`
remains available. Neither path falls back to `api.x.ai`, a PAYG key, Cursor,
or OpenRouter. Readiness fails closed unless live xAI metadata confirms Grok
Code access, coding-data retention opt-out or ZDR, and the reviewed model.
Run `task grok:login` to authorize the account and write rotating credentials
to `kv/aether/grok-bridge/credentials` in OpenBao. Runtime infrastructure is
owned by [`tofu/home/kubernetes/grok.tf`](../tofu/home/kubernetes/grok.tf);
bridge source is the private `so/grok-bridge` GitLab project. `/usage` is
best-effort and is not a readiness gate.

Claude subscription pins are `claude/sonnet-5-5`, `claude/opus-5-5`,
`claude/haiku-5-5`, and `claude/fable-5-2`. The bridge speaks native
Anthropic `/v1/messages`; LiteLLM's `anthropic/` provider owns
Chat Completions translation at its boundary. Its credential base URL is
`https://claude.home.shdr.ch` without `/v1`: LiteLLM appends `/v1/messages`.
All Anthropic connectivity —
OAuth login, refresh, and the Claude Code client identity on every request —
comes from the pinned `@earendil-works/pi-ai` dependency, so identity churn
is absorbed by dependency updates, never bridge edits. Since Anthropic's
2026-04 billing split, detected third-party clients draw per-token "extra
usage" instead of plan limits; `task claude:login` verifies plan-limit
classification with a marker request before persisting anything, and the
running bridge pauses (`403 permission_error` with `retry-after`, readiness
false, 15 min doubling to 4 h and reset by a served request) on that
classification. This is the same CLI-identity bridging posture as grok/muse and
is not sanctioned by Anthropic. There is no PAYG/Console fallback; `GET /usage`
reports the `anthropic-ratelimit-unified-*` quota windows observed on Messages
responses (polling with a 1-token probe when stale). Credentials persist at
`kv/aether/claude-bridge/credentials` (rotated refresh tokens are retained in
memory and retried against OpenBao if storage is transiently unreachable, and
`/ready` polls OpenBao when unready so re-login recovers without a restart);
runtime infrastructure is owned by
[`tofu/home/kubernetes/claude.tf`](../tofu/home/kubernetes/claude.tf);
bridge source is the private `so/claude-bridge` GitLab project. Model access
is controlled by virtual-key grants and tier membership. In-cluster egress is limited to
`bao.home.shdr.ch`, `platform.claude.com` (refresh), and
`api.anthropic.com` (inference and catalog); `claude.ai` is used only by the
workstation login. The bridge preserves native custom-tool controls, cache
markers, tool-result ordering, image/document inputs, thinking, sampling, and
stop sequences through pi-ai's payload hook. Native response events retain
distinct parallel-tool IDs, redacted thinking, refusal/stop metadata, and usage
breakdowns. Unsupported fields/tool types fail explicitly with 400; model-specific
restrictions remain Anthropic's responsibility. Image publication is gated on
the shipped bundle and tool cycles through the pinned LiteLLM image. See the
bridge's `docs/protocol-audit.md` for supported boundaries; this is not a claim
of compatibility with all current or future Anthropic features.

Only standard Grok 4.7 is approved; retired 4.6, Fast variants, and unknown
model IDs are rejected. A cached 4.6-only credential catalog cannot mark the
upgraded bridge ready: fresh account and catalog checks must approve 4.7.
The subscription selector is `grok-4.7`; native Responses reported
`grok-4.7-build` during verification, not a separate client-selectable model.
Bounded streaming Chat, a forced function-call/result round trip, and native
Responses passed against the real subscription using the upgraded local
bridge. Credentials were updated only in an isolated in-memory store;
no deployed bridge or OpenBao credential was changed by those checks.

The private Muse bridge exchanges the operator's Muse Code account grant for
the subscription-backed key and exposes only Contributor tiers:
`muse-subscription/muse-spark-1.3-contributor`,
`muse-subscription/muse-wonder-1.0-contributor` and
`muse-subscription/muse-wonder-full-1.0-contributor`, on both
`/v1/chat/completions` and `/v1/responses`. The account is on the Power Usage
plan (since 2026-10-12), so Meta's `/v1/models` also lists the Standard tiers
of Spark 1.3, Wonder and Wonder Full; the bridge refuses them, and LiteLLM has
no Standard Muse route for any caller (2026-10-13, after `seven30-foundry`'s
direct `meta/muse-spark-1.3` calls took the Power plan's weekly quota from 1% to
21% in four hours). LiteLLM serves `meta/muse-spark-1.3-contributor`,
`meta/muse-wonder-1.0-contributor` and `meta/muse-wonder-full-1.0-contributor`.
Wonder Full qualifies for frontier at max (AA v5 50) and Wonder for strong at
max (AA v5 43); Moira runs both at the caller's effort, else `high`. The old
v4-derived Wonder xhigh estimate is removed;
the general score table contains measured v5 rows only.
All draw on the same subscription quota at different per-token rates (Meta
publishes none for the subscription); on 2026-09-26 both Spark tiers returned
`Subscription quota exhausted` with the same reset time.
Rotated OAuth and subscription credentials persist in a dedicated OpenBao
record; the bridge never falls back to a PAYG Meta key.

The 2026-11-03 Muse account transport update follows omp 18.16.0: `/usage`
reads account `subs_usage` via
`POST /muse-code/key` instead of generating a probe completion. Successful
readings cache for ten minutes; failed reads back off five minutes and retain
the old observation timestamp. Partial account data cannot erase known,
unexpired limits or overwrite a stream/429 observed during the read.
The subscription-backed LiteLLM declarations use native Responses, including
Moira's fail-open aliases; LiteLLM converts Chat callers. With the same real
subscription key, Chat Completions returned `client_attestation_denied`, while
Responses completed. The 2026-11-03 scoped OpenTofu apply pinned the bridge
to digest `a3051cda507763d7f9f1fe3fb9698579dd3bd40dc81050cc3b87e7c329254f66`.
Muse, LiteLLM, Moira and its poller completed their rollouts. Public LiteLLM
Responses (JSON and streaming) and Chat-to-Responses conversion returned `OK`;
the deployed `/usage` endpoint returned 0% rolling and weekly usage. Moira's
next scheduled poll persisted both fresh windows with `ok=true`.

On 2026-11-06 the bridge inference implementation switched to pinned
omp `pi-ai`/`pi-catalog` 18.17.0. Both public protocols now use the SDK's Muse
Responses transport, tool-name normalization, history replay, and protocol
encoders rather than a handwritten relay. A direct request declaring `bash`
returned 403 `client_attestation_denied`; the SDK bridge completed tool-call
and tool-result turns on both Wonder Contributor and Wonder Full Contributor
with the same 115,288-character context (about 20k tokens), preserving the
caller's tool name. Responses SSE and Chat Completions SSE also returned the
same tool on both models. This is evidence for tool-name compatibility, not
a request-size cap. The runtime uses Bun 1.4.4 with the native SDK addon
external to the bundle. The scoped OpenTofu rollout deployed digest
`7b31fad1d2379d00195b917df5d796d42f2b58a221a8ca5e79bf29dd045566c6`.
The production check also caught LiteLLM emitting `strict: null` during
Chat-to-Responses translation; the bridge normalizes that optional field to
omission before SDK validation. Both Wonder models passed live bridge JSON
tool-call/result cycles with 109,887 characters of synthetic context and
public LiteLLM Responses SSE and Chat Completions SSE tool calls. The pod
became ready with zero restarts; `/health`, `/ready`, `/v1/models`, and `/usage`
all succeeded. The account snapshot reported 0% rolling and weekly usage.

`router/glm-5.3` uses weighted shuffle across Z.AI and Ollama Cloud with
weights 4:1. Holmes primary uses this canonical group.
GLM-5.4 (released 2026-11-23) is the standalone pin `zai/glm-5.4`: on release
day only the Z.AI coding plan served it, so it has no `router/*` pool. AA has
not scored it yet; Moira uses GLM-5.3's max score (32) as a labeled estimate,
and GLM-5.4 max replaced GLM-5.3 as the Z.AI member of `moira/balanced`.
`router/glm-5.3-flash` is a separate pool across Z.AI, Command Code,
OpenCode Go, and Ollama Cloud. Provider-prefixed Flash pins remain standalone,
including the Clinepass pin; Clinepass is not a pool member.

Other multi-provider pools are `router/muse-spark-1.3-contributor` and
`router/hy4-preview`. The Contributor pool uses Command Code's Contributor model
and the subscription bridge's Contributor model. Until 2026-09-26 the bridge leg
served standard Muse, so Colony's Contributor traffic on that leg (about 94M
prompt tokens from 2026-09-25) ran on the Standard model. OpenCode Go is not a
Contributor leg: its Muse Contributor endpoint answered "Endpoint is
unavailable" (region-limited per OpenCode's docs, 2026-09-25). The Muse router
requires streaming and is a priority pool: the subscription bridge leg
(`order: 1`) takes every request while healthy, and Command Code (`order: 2`)
serves only while the subscription is failing or cooling down. Hy4 pools
Command Code and OpenCode Go.

`router/deepseek-v4-pro` and `router/minimax-m3` each have one Ollama Cloud
backend. Their `router/*` names remain canonical. DeepSeek V4.1 Flash 1017,
the newest DeepSeek (V4.1 Pro has not shipped), is the standalone pin
`ollama-cloud/deepseek-v4.1-flash`: it has one backend, so it has no `router/*`
pool. Its measured AA v5 score is 32 at max, so it represents Ollama Cloud
in `moira/balanced`.

`router/mimo-v2.6-pro` and `router/mimo-v2.6-flash` are priority pools, not
shuffles: the Xiaomi MiMo token-plan leg (`order: 1`,
`https://token-plan-sgp.xiaomimimo.com/v1`, SOPS `litellm.xiaomi_api_key`)
takes every request while healthy, and the Command Code and OpenCode Go legs
(`order: 2`) serve only while Xiaomi is failing or cooling down. The
`xiaomi/*`, `commandcode/*`, and `opencode-go/*` MiMo pins stay addressable.
Clinepass also lists MiMo 2.6 but is not wired: it answers
`insufficient_credits` (2026-09-25).

Command Code and OpenCode Go deployments set `use_chat_completions_api: true`,
so LiteLLM serves `/v1/responses` callers through Chat Completions on those
legs. OpenCode Go answers `ModelProtocolUnsupported` on native `/responses` for
every model LiteLLM routes to it, and Command Code gave the same answer for MiMo.
On 2026-09-27 at 14:28 the Xiaomi leg entered its 300-second cooldown. Until
14:33 every `/v1/responses` request to `router/mimo-v2.6-pro` then failed on
the unbridged order-2 legs.

The CodeBuddy international route is pinned as `codebuddy/hy4-preview` rather
than added to the router pool: its endpoint accepts only streaming requests
whose first message is `system`. Colony's Pi transport satisfies both constraints.
OpenCode Go provides `opencode-go/glm-5.3-flash`, `opencode-go/hy4-preview`,
and the `opencode-go/mimo-v2.6-*` pins through `https://opencode.ai/zen/go/v1`. Go
rejects requests without `x-opencode-session` (`MissingSessionID`), so every
OpenCode Go deployment sends a static `x-opencode-session: aether-litellm` and
`User-Agent: aether-litellm/1.0` via `extra_headers`; all gateway traffic shares
that one session.
Kimi is exposed only as `kimi/k3`. Router defaults use a 120-second upstream
timeout for agentic turns, three retries, and one failed deployment before a
300-second cooldown; detailed debug mode is disabled.

The gateway declares 60 unique model names and no `model_group_alias` redirects.
Clients must send an exact `model_name`: use `router/*` for a routing group
or a provider-specific pin to choose that provider deliberately. All 13
compatibility aliases were removed; the Holmes, OMP, and Colony key allowlists
use canonical model names.
Upstream `litellm_params.model` identifiers and Colony's client-local model
labels are not gateway aliases.

Clients such as OMP and Pi discover capabilities from `/model_group/info`.
LiteLLM fills those fields from its bundled model map, which has no entry for
the custom `openai/<id>` backends, so every chat deployment except the native
`zai/` legs declares `model_info` in
[`litellm_config.yaml.tftpl`](../tofu/home/kubernetes/litellm_config.yaml.tftpl):
`mode`, `supports_reasoning`, `supports_function_calling`, `supports_vision`,
`max_input_tokens`, and `max_output_tokens` where one is published. Speech,
rerank, and embedding routes declare `audio_transcription`, `audio_speech`,
`rerank`, or `embedding`. LiteLLM (observed on 1.99.1) builds a group's entry from the first
deployment's `mode`, sets a `supports_*` flag if any deployment sets it, and
reports the largest token limit among the legs, so a mixed pool can report a
limit larger than one of its legs accepts.

Since LiteLLM 1.106, `openai/` deployments missing from its bundled model map
forward `reasoning_effort` by default. The llama-swap legs (their IDs fix
thinking) and the Command Code legs set
`additional_drop_params: ["reasoning_effort"]` so they still never receive
it. The Kimi, Qwen Cloud, OpenCode Go, Xiaomi, CodeBuddy, Clinepass,
ChatGPT, Muse bridge, SuperGrok, and Antigravity deployments set
`allowed_openai_params: ["reasoning_effort"]`; they and the Ollama legs also
declare `supported_openai_params` including `reasoning_effort`, and OMP sends
an effort level only when that list names it.
Command Code was never tested with it: its weekly limit (reset 2026-10-01)
prevented testing. Ollama legs map it to `think` natively. Z.AI's provider drops it, and
GLM reasons by default. Gemini 4 has no thinking-off route, so for
`reasoning_effort: "none"` the Antigravity bridge runs every model at `low`.
The Muse bridge raises it to `minimal`,
because Meta rejects `none`. ChatGPT returns reasoning text only when a summary
is requested, for example `reasoning_effort: {effort: high, summary: auto}`.

Local llama-swap variants have a fixed thinking mode:
`setParamsByID` overrides the client's `chat_template_kwargs`, so base IDs
never think and `:code`/`:think` IDs always do. On 2026-09-27, neither
`reasoning_effort` nor a client `enable_thinking` changed that for
`qwen3.8-27b`. Base variants therefore report `supports_reasoning: false`.

Since 2026-09-30, `qwen3.8-flash-next` (Qwen3.8-Flash-Next UD-Q3_K_XL) is the
pinned local default (`ttl: 0`, preloaded). orion, frame-gallery, assay, pharos,
openwebui task generation, docling VLM, Inquest/Holmes, and the shdrch image
generator use it. `qwen3.8-27b` loads on demand (`ttl: 900`) and evicts it,
because both cannot stay resident in 96 GB. Flash-Next pins `reasoning_effort`
per ID: the base ID has thinking off, `:code` and `:think` use `medium`, and
`:xhigh` is opt-in. The model's own default is `xhigh`, which spent 57–84k
tokens (13–21 minutes) on small coding tasks on 2026-09-30, while `medium`
passed the same tasks in 2–5k tokens. Thinking variants use Unsloth's
thinking sampling (temperature 1.0, top_p 0.95, top_k 20, presence_penalty 0).

Flash-Next is loaded by snapshot path (`-m`/`--mmproj`), not `-hf`. `-hf`
resolves the repo's latest commit and writes `refs/main` on every start;
after unsloth's 2026-11-05 re-upload it began a ~90 GB re-download, filled the
500Gi `gpu-model-storage` volume, and the failed `refs/main` write kept the
model from loading from 2026-11-05 on, failing every feed agent on
`aether/qwen3.8-flash-next`. To adopt a newer revision, free space first, drop
the pins for one `-hf` start, then re-pin the new snapshot.

The declared retirement removes Kimi K2.x, pre-5.3 GLM, DeepSeek V4 Flash,
MiMo V2.5 Pro, pre-3.8 Gemini chat models, direct OpenAI API-key models, and
all OpenRouter model routes and their retired aliases. DeepSeek V4 Pro
remains. The OpenAI provider key was
removed from SOPS and the LiteLLM Secret/environment declarations.

Since 2026-10-06 one OpenRouter route exists, for a $0 model only:
`router/ling-3.1-flash` pools the free Ling model on
`openrouter/ling-3.1-flash` (`order: 1`) and Command Code's free variant
`commandcode-free/ling-3.1-flash` (`order: 2`; its upstream 429s
intermittently). The OpenRouter leg sends `provider.max_price` 0 with
`allow_fallbacks: false`, so OpenRouter rejects the request instead of billing
if the model stops being free. The SOPS OpenRouter key is injected into
LiteLLM for this route only. OpenCode Zen also lists the model free, but its
free tier rejects non-OpenCode clients (`FreeTierError`), so it is not wired.
Moira tracks no quota for either leg (`quota: none`), so they rank after
providers with known quota.
This router group remains addressable, but is not a selected AA v5 general-tier member.

Routeway (`https://api.routeway.ai/v1`, pay-per-token, SOPS
`litellm.routeway_api_key`) backs one route,
`routeway/glm-5.3-flash-uncensored`: a community fine-tune of GLM 5.3 Flash
without the stock model's political censorship, at $0.35 in / $1.40 out per 1M
tokens. Unless a request names an effort other than `none`, Routeway returns
the reasoning concatenated onto `content`. The deployment's
`reasoning_effort_override: high` makes `deployment_adapter`
(`litellm_hooks.py`) replace any client effort with `high` on every attempt;
the hook contract test covers it. It is on the OMP keys only and has no Moira
provider rule, so Moira never ranks it.

All 19 `aether/*` routes matched llama-swap's advertised catalog in the
pre-maintenance inventory on 2026-09-24, so none was removed. Unloaded
on-demand models were retained; their cached weight files were not all
verified. `text-embedding-3-large` remains a local Qwen embedding
compatibility ID (mnemo), not an OpenAI cloud integration.

On 2026-11-14 `qwen3.6-35b-a3b` and `bge-reranker-v2-m3` were removed from
llama-swap and LiteLLM and their weights deleted from `gpu-model-storage`,
which had filled up and crash-looped ComfyUI. Holmes's `qwen-local` model is
now `aether/qwen3.8-flash-next:think`. `qwen3-reranker-4b` is the only
reranker: mnemo calls it on llama-swap directly and OpenWebUI through
LiteLLM as `aether/qwen3-reranker-4b`.

AFFiNE was decommissioned the same day: its namespace, CNPG cluster, backup
jobs, HTTPRoute, Keycloak client, LiteLLM virtual key, and the LiteLLM
`affine` MCP server and sidecar are removed, along with the
`gemini-embedding-001` alias that only AFFiNE used. Its four Ceph volumes
are retained as Released PVs, and its existing dumps and CNPG backups remain
under `postgres/affine/` and `cnpg/affine/` in `aether-db-dumps`.

`aether/inkling-2-mini` and `:think` (added 2026-11-23) run Thinking Machines'
Inkling 2 Mini, a looped MoE with 26B total and 3B active parameters, from
ggml-org's Q8_0 GGUF. It is an on-demand `llm` matrix alternative, so loading it
evicts `qwen3.8-flash-next`; the default comes back on its next request (cold
load 20-45 s measured). With the 262144-token context it holds ~65 GB of VRAM alongside
the embedding and ASR models, as much as the Flash-Next set. Both IDs reason:
effort 0.0 only shortens the thinking block. AA v5 scores it 20 against 29 for
Qwen3.8-Flash-Next. An eight-task smoke set (2026-11-23, both IDs each) passed
16/16 on Inkling and 15/16 on Flash-Next (non-thinking arithmetic), with
Inkling at ~70 and Flash-Next at ~90 output tokens/s. Flash-Next stays the
default.

Colony was undeployed on 2026-11-09 after Cicada replaced it. Its daemon,
service, HTTPRoute, runtime secret, service account, sandbox-launcher RBAC,
LiteLLM MCP registration and client grants, uptime probe, and six Grafana
alerts are removed. Cicada remains available at `cicada.home.shdr.ch`.
[`colony.tf`](../tofu/home/kubernetes/colony.tf) retains only the protected
5 GiB `colony/colonyd-data` PVC. The four Colony namespaces, the legacy
`colony-dev/colonyd-data` PVC, snapshots and backup schedules, OpenBao/SOPS
credentials, and Keycloak clients remain; deleting data or credentials is a
separate decision. The historical Grafana dashboard and `so/colony` source
remain available. Both unfinished Colony scopes were already paused, with
no live runs or sandbox pods at shutdown. This releases the daemon's
100m CPU and 2 GiB memory requests; it does not delete storage.

The model-policy cutover assigns ordinary work to balanced and keeps quality
gates and planning on stronger tiers:

| Consumers | Tier |
| --- | --- |
| Household/OpenWebUI, Orion main, dev specialist | `moira/strong` |
| Orion coordinator, standing-work runner, briefing/news/markets feeds | `moira/balanced` |
| Researcher, trip planner, frontend agent | `moira/balanced` |
| Memory dreamer and checker | `moira/frontier` |
| Cicada writers | `moira/balanced` |
| Cicada review lens (`diff`) | `moira/strong` |
| Cicada planners | `moira/frontier` |
| Narrow echo and QA smoke agents | `moira/flash` |

Cicada merges per-org server defaults (`[orgs.personal]` and `[orgs.seven30]`
in `cicada.tf`: planner/writer models, ordered fallback chains, and review
lenses) beneath each repository's `.cicada/workflow.toml`. Global defaults keep
one review lens (`diff`, `moira/strong` with `moira/balanced` fallback; the
spec, security, performance and integration lenses were removed as defaults on
2026-11-21, and gardening goals are off). Fallback windows are scoped per
`(org, model)` and `403` model access denials skip immediately to the next
fallback in the chain.
Writer Agent projections refresh immediately before a new writer session is
created. Idle projections can show the previous model until the next dispatch.
Orion owns its main/coordinator/runner/feed Agent declarations in its chart.
Explicit thread Agent choices and local-model specialists are not rewritten.
Existing Orion sessions upgrade to the selected Agent's stable revision at
their next cold start after message admission or coordinator warm-up.

Household OpenWebUI chats use `moira/strong`; its title, tag, follow-up and
search-query background tasks stay on local `aether/qwen3.8-flash-next`.
The declared `kubernetes_job_v1.openwebui_household_policy` migrates the
existing "Family Assistant" database persona and its grants to strong,
aligns `ui.default_models`, and replaces only explicit old household model
selections in user preferences. It preserves historical chats, other model
rows, capabilities and unrelated settings. A SQL hash in the Job name
recreates the immutable Job when policy changes; it fails rather than
overwriting an ambiguous persona or another model already using the ID.

Deploy the balanced Moira tier and LiteLLM model catalog before switching
consumers. Update only the existing `omp`, `omp_coder` and `colony` key
allowlists, without generating credentials or touching other keys:

```bash
nix develop --command task ansible:playbook -- register_litellm_virtual_keys.yml --tags moira-models
```

This includes `moira/balanced`, `kimi/k3.1-pro` and `chatgpt/gpt-6.1-terra`
alongside the keys' retained permissions. Deskplane's separate Terra-first
computer-use policy and targeted `deskplane-models` tag remain unchanged.
Use fresh Daimyo sessions to receive changed model grants; existing sessions
remain pinned to their revision.

Colony's tier catalogs retain conservative operating limits: balanced and
flash use 262144 context / 32768 output; strong and frontier use 272000 /
65536. Its production roles have no client-side model fallback chains:
Moira owns pool selection and fallback efforts. Tier exhaustion remains a
429; it does not silently escalate a balanced task to strong or frontier.

```mermaid
flowchart LR
    subgraph Consumers
        OWUI[OpenWebUI]
        API[API Clients]
    end

    LLM[LiteLLM]

    subgraph K8s["Kubernetes (talos-neo)"]
        LS[llama-swap<br/><i>aether/*</i>]
        RR[Rerank / embed]
    end

    subgraph Cloud["Cloud Providers"]
        OAI[ChatGPT OAuth]
        ZAI[Z.AI]
        QWEN[Qwen Cloud]
        OCGO[OpenCode Go]
    end

    subgraph MCP["MCP Tools"]
        TIME[Time]
        DP[Deskplane]
        GMAPS[Google Maps]
        TMDB[TMDB]
        COMFY[ComfyUI<br/><i>comfy-mcp sidecar</i>]
        POP[pop<br/><i>user token passthrough</i>]
    end

    OWUI & API --> LLM
    LLM --> LS & RR
    LLM --> OAI & ZAI & QWEN & OCGO
    LLM --> TIME & DP & GMAPS & TMDB & COMFY & POP

    style K8s fill:#d4f0e7,stroke:#6ac4a0
    style Cloud fill:#f0e4d4,stroke:#c4a06a
```

See [`tofu/home/kubernetes/litellm_config.yaml.tftpl`](../tofu/home/kubernetes/litellm_config.yaml.tftpl) for the declared model list and MCP registry. Google Maps MCP is opt-in: when `google.project_id` exists in SOPS, [`tofu/google/main.tf`](../tofu/google/main.tf) provisions the Google Maps API key, keeps it in Terraform state, restricts it to Maps APIs, and passes it to the LiteLLM sidecar as `GOOGLE_MAPS_API_KEY`. Google Cloud admin access is keyless after bootstrap: the first apply uses a human Application Default Credential from `gcloud auth application-default login`, then `task login` writes Workload Identity Federation external-account credentials for future OpenTofu runs instead of using a service-account JSON key.

qBittorrent is registered as `qbittorrent`: the `qbittorrent-mcp` sidecar in the LiteLLM pod (qbittorrent-mcp-rs, SSE only on `localhost:3000`, bearer token `random_password.litellm_qbit_mcp`) logs in to `qbittorrent.qbittorrent.svc` with the exporter's WebUI credentials. The registry's `allowed_tools` hides `shutdown_app`, `set_app_preferences` and `install_search_plugin`. Only the `daimyo-orion` key's scope includes it, for Orion's `rogue` agent (grant in `orion.tf`, tool lists and ask policies in `orion_agent_tools.tf`, the Org's external host allowlist in `daimyo.tf`); it is left out of the OpenWebUI key's list because OpenWebUI is multi-user.

Home Assistant is registered as `homeassistant`: the `ha-mcp` sidecar in the LiteLLM pod ([homeassistant-ai/ha-mcp](https://github.com/homeassistant-ai/ha-mcp) 9.0.0, `ha-mcp-web` on `127.0.0.1:8009/mcp`) calls `https://ha.home.shdr.ch` with SOPS `homeassistant.telemetry_token`, the owner account's long-lived token that the Prometheus scrape also uses: ha-mcp's edits log under that user, and rotating the token breaks both. It binds loopback because standard-mode HTTP has no authentication beyond the URL path; probes exec against its `/healthz`. The settings UI, PyPI update check and HACS auto-refresh are off, and its pre-edit auto-backups live in an `emptyDir`, so they are lost when the pod restarts. All 77 default tools are exposed. Only the `daimyo-orion` key's scope includes it. The Orion chart (`so/orion` `deploy/helm/orion/values.yaml`, grant `homeassistant`) allows reads, `ha_bulk_control`, and todo and calendar items without approval. Everything else asks first: `ha_call_service`, whose `ws_command` sends any WebSocket command, `ha_call_event`, and every configuration, registry and system tool.

Karakeep is registered as `karakeep`: the `karakeep-mcp` sidecar in the LiteLLM pod installs `@karakeep/mcp` 0.34.0 and `supergateway` 4.2.1 from npm at startup. Supergateway serves the stdio-only server as stateless streamable HTTP on `127.0.0.1:8010/mcp`, starting one `karakeep-mcp` process per request; probes exec against its `/healthz`. It calls `http://karakeep.karakeep.svc.cluster.local:3000` with SOPS `karakeep.mcp_api_key`, a Karakeep API key named `orion-mcp (litellm karakeep-mcp)` on Shedrach's account. The key is scoped to `bookmarks`, `highlights`, `lists` and `tags` (`readwrite`) plus `assets:read`, so user, admin, feed, rule and webhook endpoints answer 403. Only the `daimyo-orion` key's scope includes the server. Orion's chart grant allows all 29 tools, except that `delete-bookmark`, `delete-highlight`, `delete-list`, `delete-tag` and `update-list` (which can make a list public) ask first.

Nextcloud is registered as `nextcloud`: the `nextcloud-mcp` sidecar in the LiteLLM pod runs [cbcoutinho/nextcloud-mcp-server](https://github.com/cbcoutinho/nextcloud-mcp-server) 0.213.2 (`ghcr.io/cbcoutinho/nextcloud-mcp-server:0.213.2@sha256:655c2864...`, the multi-arch index digest) as native streamable HTTP on `127.0.0.1:8017/mcp`, with no auth on the listener. It starts with `--enable-app webdav --enable-app sharing --enable-app calendar --enable-app contacts`, so only the 55 Files, Sharing, Calendar (including todos) and Contacts tools register; semantic search is off. Probes exec `python` against `/health/ready` and `/health/live`, neither of which calls Nextcloud. It calls `http://nextcloud-server.nextcloud.svc.cluster.local` over cluster DNS, not Caddy, in single-user BasicAuth mode as Shedrach's own Nextcloud account (uid `f843d136dcb36f7fbf3699c26ae9dfaa12d8d0637ca9ee4335f1da1c1264b02a`, `local.nextcloud_mcp_uid`) with a dedicated app password named `orion-mcp (litellm nextcloud-mcp)`, and sets `NEXTCLOUD_PUBLIC_URL=https://nextcloud.shdr.ch` for the deep links in tool results. Orion therefore reaches all of his files, shares, calendars, task lists and address books; the account is in Nextcloud's `admin` group, but only the four tool groups above register. `kubernetes_job_v1.nextcloud_mcp_bootstrap` in `nextcloud.tf` installs the Calendar, Contacts and Tasks apps and creates the app password from `random_password.nextcloud_mcp_app_password`: the 40-character value lives in tofu state, as `MCP_APP_PASSWORD` in Secret `nextcloud-mcp` and as `NEXTCLOUD_MCP_PASSWORD` in `litellm-env`, with no SOPS entry. Revoking the app password under Settings > Security > Devices & sessions cuts the access. Only the `daimyo-orion` key's scope includes the server. Orion's grant, the revocation and rotation details and the verification record are in [Orion](orion.md#nextcloud).

PubMed (`pubmed`), OpenFDA (`openfda`) and OpenAlex (`openalex`) are loopback sidecars in the LiteLLM pod scoped to the `daimyo-orion` key only; pins, ports, secrets and allowlists are in the [Orion gateway MCP table](orion.md#gateway-mcps).

Withings is registered as `withings`: the hosted `https://mcp.withings.com/mcp` with `auth_type: oauth2` and `oauth2_flow: authorization_code`. The Withings+ account completed OAuth 2.1 consent with PKCE and dynamic client registration on 2026-11-03. No client secret is used. The public `client_id` is pinned in `litellm_config.yaml.tftpl` so refresh can identify the registered client after a gateway restart. This LiteLLM build rejects `token_endpoint_auth_method: none`; omit that field for this public client.

LiteLLM stores the access and refresh tokens encrypted under machine user `orion` and server ID `290f602063f38e12040b05d3d2576974`. `register_litellm_virtual_keys.yml` (`--tags orion-mcp`) binds the `daimyo-orion` key to that user and includes `withings` in its server scope. The gateway sets `PROXY_BASE_URL=https://litellm.home.shdr.ch`. Start consent at the gateway's `/withings/authorize`, not at its upstream redirect: the browser must receive LiteLLM's state cookie before returning to `/callback`. An upstream link obtained by following the redirect in a script leaves the user's browser without that cookie and produces "Authentication incomplete".

Verification after the gateway restart: the stored login survived; provisioning the same credential with a one-second expiry and making an authenticated `get_user_profile` call exercised automatic refresh, which stored a new three-hour expiry. The hosted catalog contains 22 tools. Orion main commit `9ef28caa653f19d8fb696e3a41985eeea3fc2271` adds all 18 reads directly and requires approval for `save_memories`, `delete_memories`, `log_symptoms` and `log_measures`; the existing shared grant also covers `orion-molecule`. The preceding Withings `2555` service errors affected account/developer routes from both local and AWS egress while the storefront and MCP discovery worked; the user later confirmed recovery.

The Withings grant is deployed in Orion release `9ef28caa653f19d8fb696e3a41985eeea3fc2271`. Real thread `01M6GPNPJK27ADDEE7VERV3FE8` successfully called native `get_user_profile` and `list_available_metrics`; the retained catalog result contained 29 metric headings. The initial cold turn answered before background MCP discovery completed; the following turn discovered the tools and passed. No health-data writes were exercised.

MCP tool calls get LiteLLM's default 60 s cap (`LITELLM_MCP_CLIENT_TIMEOUT`). An overrun returns HTTP 504, which closes the caller's whole MCP session, so a registry entry can raise its own cap with `timeout`. The Seven30 Foundry virtual key (`seven30-foundry`) was created through the LiteLLM API and its value is not in SOPS. `ansible/playbooks/register_litellm_virtual_keys.yml` (`task configure:litellm-keys`) finds it by alias and sets its `object_permission.mcp_servers`: Deskplane (browser-backed `search_web`, `scrape`, `parse_document`) and Finviz. The same playbook deletes the live keys of retired aliases (`firecrawl`, `hermes_beryl`, `hermes_tungsten`) by alias.

Deskplane's web tools stay under that 60 s cap without a registry `timeout`: `scrape`'s `timeout_ms` (default 30 s) bounds the whole fetch → headless → headful ladder, and `search_web` reranks SearXNG's top 15 with `DESKPLANE_MCP_MODEL`, falling back to SearXNG's order after 6 s. The web engine's pool browsers are Deskplane session Pods; their profiles set `priorityClassName = aether-batch` in `tofu/home/kubernetes/deskplane.tf`, because bare Pods are not covered by the namespace-tier priority defaults in `kyverno.tf` and otherwise run at `aether-sandbox` (0). Deskplane replaced the self-hosted Firecrawl, retired 2026-10-14. In the bench run that day (`mcp/bench/vs_firecrawl.py` in the deskplane repo, blind judge in both orders), Deskplane read 51 of 56 training URLs to Firecrawl's 38 (judge 46-1, 9 ties) and 23 of 27 held-out URLs to 19 (17-6, 4 ties).

Browser sizing was measured on 2026-10-22 over the full available 30-day Prometheus window (runtime samples actually begin 2026-09-29): 203 distinct session Pods, including startup and page-load bursts, evaluated every 30 seconds. The `default` and `gpu` profiles request 200m CPU rather than 500m; the 4-CPU/8Gi limits are unchanged. CPU 5-minute-rate p95/p99 were 21m/180m for the shared headless image, 65m/84m for `chrome-cdp`, and 138m/168m for `cua-ubuntu`. This reclaims 300m CPU per new session (0.6/4.8/5.7 cores at 2/16/19 sessions); existing session reservations are not changed in place. Memory working-set pooled p95 was 473/622/2201 MiB respectively. Image memory requests are 1Gi for headless and tunnel, 1536Mi for `chrome-cdp`, and 3Gi for `cua-ubuntu`; other images retain the profile's 1Gi request without a measured sizing claim. Raw per-Pod 30-day p95 maxima were 1031/1518/2320 MiB. The approved headless request deliberately accepts the worst individual Pod's 7Mi (0.7%) excess as measurement noise rather than adding 128Mi of reservation to every browser; re-evaluate if headless OOMs or evictions appear. All chosen requests exceed their image's pooled p95, and no OOM events were recorded. Memory reservation increases by 512Mi at the observed 2- and 16-Pod live counts and the 19-Pod cAdvisor-sampled peak (each had one `chrome-cdp` and otherwise headless browsers), rather than yielding a memory saving. The tunnel catalog entry uses the same headless image; its historical samples cannot be separated because kube-state-metrics Pod labels were not exported.

The live sizing canary used a fresh isolated headless session before and after deployment, forced browser execution with caching disabled, and ran the same ten static/JavaScript URLs three times sequentially after one discarded warm-up. Both runs succeeded 30/30 with no cold failures. Successful-request p50 changed from 2.412s to 2.452s and p95 from 3.798s to 4.012s (+5.64%, below the 10% regression gate). The new runtime Pod was observed requesting 200m/1Gi with 4-CPU/8Gi limits. Its sampled throttled-period fraction was 4.22% versus 3.26% before, with zero OOM events; limits remain unchanged. Only the isolated canary sessions were stopped afterwards; live pool sessions were preserved.

Orion's answer engine extracts pages through Deskplane's REST API (`POST /api/web/scrape` on the `deskplane` Service, proxied by `deskplane-serve` to the MCP pod's web engine). It authenticates with the `deskplane-orion-token` API token, which `deskplane.tf` limits to `/api/web` with `allowedPathPrefixes`; `orion.tf` passes it as `DESKPLANE_API_TOKEN`.

Deskplane also serves CDP over authenticated discovery and short-lived tickets.
The `headless-chromium-tunnel` catalog image is for offline workload previews:
its session Pod can reach only DNS and the serve proxy on port 8888, and its
proxy credentials refuse public destinations. The browser returns localhost
requests through the workload's tunnel. `deskplane.tf` trusts Daimyo task
tokens for `personal`, `qa` and `seven30`; the Ivy project, CI deployment
permission and model ceiling are declared in `daimyo.tf`.

The `android` catalog image runs the Android emulator (x86_64 Google Play
system image, API 35) headless. scrcpy draws the phone's screen as the only
window on a 720x1600 KasmVNC display with no desktop or window manager, so
`/s/<session>` (and Orion's Screen tab) shows just the phone, and taking over
turns clicks into taps (right-click is Back).
The image pins the `kvm` profile, which requests `devic.es/kvm`: the
`generic-device-plugin` DaemonSet in `deskplane.tf` advertises `/dev/kvm` four
times on every amd64 Talos node (each is a Proxmox VM with CPU type `host`, so
nested KVM works), and the pod is neither privileged nor mounts host paths.
The image publishes its adb server on control port 5038 once Android has
booted, and deskplane-mcp drives it over adb: `open_session(kind="phone")`
(`DESKPLANE_MCP_PHONE_IMAGE_REF`), the generic `screenshot`/`click`/`type_text`/
`key`/`scroll`/`navigate` tools, and the opt-in `phone` tool profile
(`phone_swipe`, `phone_long_press`, `phone_elements`, `phone_apps`,
`phone_launch_app`, `phone_foreground_app`). Orion's `web` grant has all of
them (release `8d54e7d4`). Android's first boot of a fresh data partition
took 70-100 s, so the image build runs it once (`start-android --bake`, with
the CI job's `/dev/kvm`) and every session boots a copy of that phone: 25-38 s
of Android boot, and 44 s from pod creation to Ready on talos-neo
(2026-11-24). A quickboot RAM snapshot restored no faster (20 s to load its
2.5 GB), so the image has none. The image is 5.2 GB compressed, and the
`deskplane-android-prepull` DaemonSet keeps it on talos-neo. Only neo: on smith the cached image
plus a nightly backup job's 51 GB of ephemeral storage put the
node into DiskPressure. A phone pod held 3.6 GiB of anonymous memory after
boot, and amd64 memory requests ran at 92-98%, so in practice memory, not KVM
slots, limits how many phones run at once.
This was rolled out on 2026-11-23 and 24 without a tofu apply: the
device-plugin and pre-pull DaemonSets and the `deskplane` Helm release
(revision 131) were set by hand to exactly what `deskplane.tf` renders,
because every targeted plan also pulled in `talos_machine_configuration_apply`
for all eight nodes with a sensitive-only diff. Tofu state lags the cluster
for those three resources until the next apply.

Deskplane's transient browser lifecycle uses a 15-minute controller idle lease,
independent of its maximum TTL. Real API/proxy/MCP activity renews persisted
`status.lastSeenAt`, so MCP rollout or caller-registry loss cannot reset idle age.
MCP allocation reuses matching browsers belonging to the exact task actor; cleanup
is not agent-wide. REST `POST /api/sessions` retains create semantics. Ivy's HTTP
grant calls this route directly, so its client should retain/reuse session names
and stop obsolete browsers rather than allocate another on reconnection. This
avoids silently sharing browser page state between parallel REST consumers.
Daimyo's independent 30-second worker calls authenticated
`POST /api/sessions/release` after terminal backend teardown, using a small
database pool separate from task lease renewal. With a responsive database and
release endpoint, release completes within 120 seconds after the backend handle
clears, including one recoverable release failure and retry. A hung teardown falls
back to the 15-minute idle lease; this is not an unconditional terminal-to-release
deadline. Cleanup tokens preserve the exact task identity but authorize only that
release endpoint. Persistent sessions and the two
`svc:deskplane-mcp` reserved web-pool sessions are excluded from idle/release
cleanup. Pool replacement and closed-CDP reconnection happen before serving
requests rather than returning a stale connection error to Orion.

Lease rollout is declarative and staged: first the Go service/chart in
`sessions.idleLeaseMode: observe`, then the new MCP with `enforce`. Observe mode
records activity and logs would-expire decisions without idle deletion. The chart
derives expected pool images/counts from the actual MCP settings. Until all are
Ready and `poolReserved`, a visible bootstrap-pending gauge/log accompanies
protection of actor-less, undelegated MCP-service sessions. A durable namespace
ConfigMap records completion, so neither restarts nor a pool's four-hour TTL
replacement resets the transition. Once complete, unreserved service canaries
expire from their original persisted activity timestamp. MCP startup reserves both
engines before readiness or its idle reapers start. If bootstrap remains pending,
inspect `deskplane_pool_bootstrap_pending` and correct pool settings, connectivity,
or capacity through IaC rather than manipulating reservations or the marker with
`kubectl`. Switching back to observe disables idle enforcement without changing
activity recording or maximum TTL enforcement.

The 2026-10-23 rollout exposed a duplicate-key trap: two `sessions` keys in the
HCL `yamlencode` object silently discarded the first block's `observe` setting,
so revision 108 actually ran in enforce mode. The bootstrap guard protected the
legacy service pool until migration completed. Keep quota and idle mode in one
`sessions` block; inspect the rendered plan values, not only the source diff.
Revision 111 runs Go/chart `c1ecf1a1` and MCP `5ad1d1b9`. Headful pool adoption
matches the configured image and reachable control endpoint, not `runtime.type`:
`chrome-cdp` uses `kasmvnc` with CDP on 9222. Requiring `type=cdp` skipped headful
pool reservations on restart and created an extra browser. The corrected rollout
adopted both existing pool Pods with no new browser Pods, and its first scrape
returned HTTP 200. Failed CDP connection/reservation attempts now emit warnings.

An untouched transient canary persisted `lastSeenAt=2026-10-23T05:13:46Z`, crossed
the MCP rollout at 05:17:32Z, and its Pod stopped at 05:28:47Z (901 seconds).
A separate active canary survived 55 minutes of activity renewals and was stopped
explicitly afterward. A scrape after more than 30 minutes without pool requests
returned HTTP 200. The live canaries used the MCP service identity, so their
cleanup does not distinguish the controller from the MCP reaper; controller-only
expiry remains covered by regression tests. Daimyo task-terminal live acceptance
is pending its separately coordinated server deployment, not claimed by these
Deskplane-only observations. Reserved pools still have a four-hour absolute TTL;
reservations bypass idle expiry, not maximum lifetime.

ComfyUI is on the gateway as MCP server `comfyui`: Comfy-Org's official
[`comfy-mcp`](https://github.com/Comfy-Org/comfy-mcp) (0.10.0, with comfy-cli
1.22.0) in the `comfy-mcp` sidecar of the LiteLLM pod (`litellm.tf`). It is
stdio-only and needs `mcp>=2`, so `mcp-proxy` (`mcp<2`, separate venv) serves it
over streamable HTTP on `127.0.0.1:8008`. comfy-cli refuses to read
`/object_info` from a non-loopback host in local mode, so the sidecar runs a
small TCP forwarder from `127.0.0.1:8188` to the in-cluster ComfyUI Service and
leaves comfy-cli on its default target. `allowed_tools` in the registry exposes
18 of the 39 tools — generation (`generate_image`, `run_template`,
`run_workflow`), jobs and outputs (`job`, `fetch_outputs` with
`inline_images`), templates, workflow slots and validation, `nodes`,
`search_models`, `system_stats`, `free_memory`. Blocked tools return 403;
blocked are install/update/version switching, model downloads,
launch/stop/restart, logs, partner/auth/billing (no `COMFY_API_KEY` is set, so
partner nodes cannot spend), and `upload_file`, which uploads any file the
sidecar can read into ComfyUI's `input/`. Without `upload_file`, editing an
existing image is not possible through the gateway. Verified 2026-10-19 through
`/mcp-rest`: `generate_image` (Z-Image Turbo template) completed in 5.5 s and
`fetch_outputs` returned the PNG inline; `install_node` returned 403.

The `openwebui` virtual key has MCP tool search on
(`object_permission.mcp_tool_search_enabled`, set by
`ansible/playbooks/register_litellm_virtual_keys.yml`). OpenWebUI's native MCP
client sees only `mcp_tool_search` and `mcp_tool_call`, not every gateway tool.
On 2026-10-04 that cut the schema payload per chat from 328 tools (~73.6k
tokens) to ~210 tokens. The model searches by keyword, then calls the tool by
name. Ranking is token overlap on tool name plus description, with no
embeddings. Siren's generated tools have no descriptions, so they match on
name only, and long natural-language queries can rank them below other
servers. Search covers only the servers listed in
`litellm_openwebui_mcp_servers`, so update that list when a server is added to
`mcp_servers`. In LiteLLM 1.99.1, search returns results over `/mcp/` but `[]`
over `/mcp-rest`.

Since 2026-11-25 new OpenWebUI chats use Meridian instead
(`tofu/home/kubernetes/openwebui.tf`, connection `meridian`, tool id
`server:mcp:meridian`): the search form `…/mcp?tools=search`, with the
signed-in user's Keycloak token, which carries Meridian's audience
(`keycloak.tf` `openwebui_meridian_audience`). The connection is open to every
OpenWebUI user, and Meridian (`tofu/home/kubernetes/meridian.tf`) decides what
each sees: `access` names a person (`keycloak/shdrch` gets everything), and
`roles` gives whoever holds the realm role `openwebui-user` the sources that
only read public information (time, TMDB, ESPN, Finviz, Ticketmaster,
OpenAlex, PubMed, openFDA, Google Maps). A user with neither sees no tools. The LiteLLM
connection described above is still configured, for Daimyo's own MCP, but is no
longer on by default.

The `dev` and `rogue` Daimyo agents' gateway grants (ClickStack, qBittorrent)
also go through Meridian since 2026-11-25, with a task token for audience
`meridian` (`tofu/home/kubernetes/orion.tf`); the `orion` agent's grants in the
so/orion chart still go through LiteLLM.

Meridian's `deskplane` and `pop` sources need to know who is calling:
Deskplane keeps each caller's sessions apart and pop gives roles. Since
2026-11-25 Meridian does not sign a token of its own for them. It exchanges
the caller's token at the caller's own issuer (RFC 8693, `exchange` in
`tofu/home/kubernetes/meridian.tf`) for one addressed to the server:

- A person's Keycloak token is exchanged at Keycloak by the confidential
  client `meridian-exchange` (`tofu/home/keycloak.tf`). The result has audience
  `deskplane` or `pop`, and of the person's realm roles only `pop:deploy` and
  `pop:create`. Deskplane takes these tokens through a workload issuer entry
  for the realm with `principalClaim: preferred_username` and
  `clients: [meridian-exchange]` (`tofu/home/kubernetes/deskplane.tf`), so the
  person holds `user:<username>` there and sees the sessions agents opened on
  their behalf.
- An agent's Daimyo task token (audience `meridian`) is exchanged at its org's
  token endpoint, `POST https://daimyo.home.shdr.ch/orgs/personal/token`. Org
  `personal` allows it from `meridian` to `deskplane` and `pop` only
  (`tokenExchange` in `tofu/home/kubernetes/daimyo.tf`). Deskplane and pop
  already trust that issuer for the agents' direct grants. On 2026-11-25 no
  agent's grant reached Deskplane or pop through Meridian, so this path was
  checked by Daimyo's and Meridian's tests and by the live endpoint's
  refusals, not by a live agent call.

Meridian has no signing key and neither server trusts it as an issuer. A call
to either source reaches Keycloak or Daimyo first, unless an exchanged token
for that caller is still fresh.

pop (`https://pop.home.shdr.ch/mcp/aether`) is registered with
`auth_type: oauth_delegate`: callers are admitted by their `x-litellm-api-key`,
and their own `Authorization` bearer is forwarded to pop unchanged, so pop
authorizes and audits the real user rather than a gateway identity. OpenWebUI's
LiteLLM connection is `system_oauth`, which adds the signed-in user's Keycloak
access token next to the virtual key; the `openwebui` client carries audience
`pop` (`keycloak_openid_audience_protocol_mapper.openwebui_pop_audience`) and the
realm-roles `roles` claim, so pop sees the user's `pop:deploy` / `pop:admin`.
Its default scopes include `basic`, without which Keycloak 26 access tokens
have no `sub` and pop answers 401. Open WebUI drops its stored Keycloak session
when the refresh token expires (realm SSO max 12 h, idle 2 h) but keeps the
user signed in, after which `system_oauth` sends no token (log:
`No OAuth session found`) until they sign in again.
Verified 2026-10-11 through the gateway: with a user token, the `pop-*` tools are
searchable and `alias_set` lands in pop's events as that user (`via=mcp`); with
only a virtual key, pop answers 401 and its tools are absent from search. pop
must stay the only `mcp_servers` entry that consumes the caller's
`Authorization` (`true_passthrough`/`oauth_delegate`): with two, LiteLLM
withholds it from aggregate listings (RFC 9700 cross-resource replay guard).
LiteLLM's SSRF guard blocks its OAuth metadata discovery for pop
(`auth.shdr.ch` resolves to 10.0.2.2) and logs warnings at startup; forwarding
does not depend on it.

LiteLLM converts MCP tools without a description into OpenAI tools with
`description: null`, and llama.cpp b11223+ rejects that. The
`tool_description_sanitizer` hook in `litellm_hooks.py` removes the null
before deployment selection.

#### Model access per org (LiteLLM teams)

Which models a caller may reach is a LiteLLM team's model list; Moira holds
no org config. Daimyo orgs are owners (`personal`, `seven30`; `qa` for
daimyo's own tests) and tools such as Cicada and Orion act inside them. Each
daimyo org in `daimyo_litellm_team_orgs` (`daimyo.tf`, today `seven30`) sets
`Org.spec.litellm.team` to its own name, and daimyo mints that org's model
keys in that team, Cicada's included. Long-lived keys join a team by alias
(`litellm_team_keys`: `seven30`, `seven30-foundry`). Teams and their lists
live in `register_litellm_virtual_keys.yml` (`litellm_teams`, `--tags
teams`): `seven30` has explicit team access to `moira/frontier`, `moira/strong`,
`moira/balanced`, `moira/flash`, `moira/cyber`, and the concrete `claude/*`,
`chatgpt/*`, `meta/*`, and shared pool models listed there (Claude and ChatGPT
enabled 2026-12-21). For a team key the
`moira_router` hook sends Moira only the team's concrete names
(`_team_bound`), so `moira/strong` routes among the team's members; it never
fails open to a tier alias's static default and drops out-of-team
fallbacks. Keys without a team (the `personal` org's) behave as before.

### Moira

Moira ([`tofu/k8s-apps/moira.tf`](../tofu/k8s-apps/moira.tf),
source `so/moira`) is a quota-aware decision service called by LiteLLM.
It does not proxy completions: clients still call LiteLLM, whose
`moira_router` pre-call hook
([`tofu/k8s-apps/litellm_hooks.py`](../tofu/k8s-apps/litellm_hooks.py),
mounted as `aether_hooks.py`) asks Moira's `POST /decide` (bearer
`MOIRA_DECIDE_TOKEN`, 1.5 s timeout) which concrete model a `moira/<tier>` or
`router/*` request should use. Moira answers from an in-memory quota cache
refreshed from Postgres every 30 s: the chosen model rewrites the request,
anything else passes through unchanged. General tiers use integer-rounded
[Artificial Analysis Intelligence Index v5](https://artificialanalysis.ai/leaderboards/models)
measurements from `so/moira/data/aa_scores.yaml`, with explicit pool-aware
membership in [`moira/tiers.yaml`](../tofu/k8s-apps/moira/tiers.yaml):

| Tier | AA v5 band | Distinct configured quota pools | Representatives (AA-rated effort) |
| --- | --- | --- | --- |
| `moira/frontier` | 50 and up | 4 | Opus 5.5 max; GPT-6.2 Sol max; Muse Wonder Full max; Gemini 4 Neon xhigh |
| `moira/strong` | 40–49 | 6 | Kimi K3.1 Pro max; GPT-6.1 Terra xhigh; Muse Wonder max; Sonnet 5.5 high; Gemini 4 Neon low; Qwen4 Max xhigh |
| `moira/balanced` | 30–39 | 8 | Grok 4.7 high; Haiku 5.5 xhigh; Qwen3.8 Max xhigh; DeepSeek V4.1 Flash 1017 max; GLM-5.4 max (estimated 32); MiMo V2.6 Pro on Xiaomi, Command Code and OpenCode Go |
| `moira/flash` | 25–29 | 7 | GLM-5.3 Flash max on Z.AI and Ollama Cloud; GPT-6 Luna max; MiMo V2.6 Flash on Xiaomi, Command Code and OpenCode Go; Gemini 4 Hydrogen low |

Each general tier has one concrete model/effort representative per shared
provider quota. ChatGPT, Claude and Muse each remain one globally shared pool
across tiers, not new allowance per alias. Xiaomi, Command Code and OpenCode
Go are separate purchased pools. Gemini 4 Argon high scores 50 but remains
gated until its distinct quota is reported. GLM-5.3 Flash now has a measured
v5 score of 28, replacing the provisional estimate. Gemini 4 scores (Neon low
44 / medium 55 / high 60 / xhigh 61; Hydrogen 27 / 41 / 51 / 54) were fetched
2026-11-23.

`moira/cyber` uses the separate AA [Cyber Index v1](https://artificialanalysis.ai/evaluations/artificial-analysis-cyber-index):
score at least 40 and zero safety blocks in all three evaluations. Its
`cyber:` measurements in `data/aa_scores.yaml` were checked on 2026-10-30.
The curated `members` select eight independent quota pools: Kimi K3.1 Pro;
DeepSeek V4.1 Flash 1017 on Ollama; Grok 4.7; MiMo V2.6 Pro on Xiaomi,
Command Code and OpenCode Go; GPT-6 Luna; and GLM-5.3 Flash on Z.AI.
Kimi and GLM Flash use the verified max operating profiles, without claiming
separate max-effort cyber measurements for their native/default AA rows.
Historical K3/Spark rows and the invalid GPT-6 Sol → GPT-6.1 Sol score mapping
are removed. Unverified
Sol/Terra, Muse Wonder and Gemini 4 cyber results are not borrowed from their
general intelligence scores.

`gpt-6-astra` and the `aether` and disabled `clinepass`
providers are excluded from score-based tiers. Unscored models are not tier
candidates. Named groups have their own explicit membership; this preserves
the unscored local computer-use fallback.

Tier `members` pin the concrete model and the AA-rated effort that admits it:
that exact effort's score (never another variant's) must sit in the band. In
the general tiers the routed model then runs at the caller's effort, clamped by
`effort_caps`, else at its `effort_defaults` entry in `tiers.yaml` (`high` for
Opus, Sol, Muse, Kimi, Terra, Sonnet, Qwen4 Max, Grok, Haiku and Luna; the
rest keep their rated effort). Native `default` members without a default send
no effort. `moira/cyber` still runs each member at its rated effort, where its
refusal rate was measured. Score bands and the cyber refusal ceiling still
guard eligibility. Tiers without `members` retain score-only effort selection.

Ranking uses quota freshness (fresh > stale > unknown), urgency (remaining
quota per hour until reset), then score. Sessions stick while the pinned
model remains eligible (30 minutes idle). A decision returns up to two
fallbacks, each with its own selected effort; the deployment adapter applies
the effort for each actual attempt. Exhaustion returns
`429 {"error":{"type":"tier_exhausted",...}}` with `earliest_reset` and
`Retry-After`; unknown tiers return `400 unknown_tier`.

The `moira`, `moira-poller` and `moira-chatgpt-usage` containers run one
`so/moira` image digest (`local.moira_image` in `moira.tf`). No roll trigger
acts on them: a new build ships by changing that digest, and the digest it
replaces is the rollback image.

When `/decide` times out or does not answer 200, no in-flight lease exists, so
the hook keeps the request off every provider that `tiers.yaml` caps in
`max_in_flight` (Claude and ChatGPT, passed as `MOIRA_CAPPED_PREFIXES`):

- It reuses the newest route Moira gave the same request shape, if at most
  10 minutes old, without its lease and without capped models.
- With no cached route, the request reaches the static `moira/<tier>` default.
  A team key gets 503 instead.
- Capped models are removed from the caller's `fallbacks`, and caller
  `context_window_fallbacks` and `content_policy_fallbacks` are dropped.
- When only capped models remain (for example `moira/frontier` and
  `moira/computer-use` with no cached route), the caller gets 429 with
  `Retry-After: 30`.

A 200 answer that is unusable still leaves the request unchanged for a key
without a team. Static defaults: GPT-6.3 Astra for frontier, Muse Wonder Full
max for strong, Ollama DeepSeek Flash max for balanced and cyber, MiMo V2.6 Pro
for flash, and GPT-6.1 Terra for computer-use.

Each `/decide` call sends a `request_id` of `<litellm_call_id>#<random hex>`.
Moira names the lease after it, so a repeated `x-litellm-call-id` cannot share
a lease. To join `moira.decision` to `LiteLLM_SpendLogs`, remove the last `#`
suffix: `regexp_replace(request_id, '#[0-9a-f]{32}$', '')` equals
`metadata.litellm_call_id`.

Discovery advertises conservative pooled
operating caps: 272000 input / 128000 output for frontier, strong, flash and
cyber; 500000 / 65536 for balanced. Cyber does not advertise named forced
tool choice across its mixed pool. Standalone pins retain their provider-specific limits.
Because routing happens inside LiteLLM, every caller gets it regardless of
entry point (gateway or in-cluster Service DNS).

A second hook in the same file, `deployment_adapter`, adapts every deployment
attempt from the selected deployment's `model_info`: `supports_forced_tool_choice:
false` (MiMo V2.6 Pro, unreliable with a named forced
`tool_choice` in the 2026-09-25 probe) softens a forced `tool_choice` to
`"auto"`, and `max_output_tokens` clamps `max_tokens`, `max_completion_tokens`
and `max_output_tokens` to the deployment's cap. Each change logs one INFO
line; a fallback attempt still sees the client's original request. Proved by
`tofu/k8s-apps/litellm_hooks_contract/run.sh` against the pinned image. The
`litellm-hooks-contract` merge request job runs the same assertions in CI. Its
image in `.gitlab-ci.yml` must equal `litellm_image` in `litellm.tf`, so change
both together.

Keys calling `moira/*` need the requested alias in their model allowlist.
An allowed alias authorizes its configured members; concrete-only allowlists
are filtered against those concrete models. The hook passes the allowlist
to `/decide`, because LiteLLM does not re-check the rewritten model after
the hook replaces `data["model"]`. Synchronize existing OMP, Coder and Colony
grants without creating/deleting keys through
`task ansible:playbook -- register_litellm_virtual_keys.yml --tags moira-models`
inside the Aether Nix shell.

Quota sources per provider: Z.AI, Kimi, Command Code, OpenCode Go, Clinepass
and Ollama Cloud are polled at their quota endpoints by `moira-poller`; Muse,
Antigravity and SuperGrok windows come from the in-cluster bridges' `/usage`;
Xiaomi, Qwen Cloud and CodeBuddy are counted locally from LiteLLM spend
logs; ChatGPT windows come from the `moira-chatgpt-usage` sidecar in the
LiteLLM pod, which reads the subscription OAuth `auth.json` from the
`litellm-chatgpt-auth` PVC and serves `/usage` to the poller on `:9090`.
Passive signals (response headers, 429 bodies, Muse usage events, CodeBuddy
credits) refine the same windows.

Quota plans in [`tofu/k8s-apps/moira/tiers.yaml`](../tofu/k8s-apps/moira/tiers.yaml):
Xiaomi's Standard annual pool is 132B credits, valid through 2027-11-03
23:59:59 UTC. Its 2026-11-06 operator console screenshot calibrates usage to
36,742,997 credits at 2026-11-07 00:44:29 UTC; subsequent usage is counted locally.
Qwen Cloud's 180k-credit 30-day cycle and CodeBuddy Pro's 1000-credit monthly
cycle are configured and calibrated from their provider readings. Qwen and
CodeBuddy rates are recorded in `tiers.yaml`; they are not unknown placeholders.
Ollama Cloud
is polled at its own quota endpoint.
Moira's state lives in the `moira` database on `litellm-cnpg` (managed role
`moira`, which also reads LiteLLM spend data for local credit accounting). `moira.decision`
logs each routed or refused request for 7 days (chosen model, fallbacks, pin,
ranked candidates, exclusions), keyed by the hook's `request_id`: LiteLLM's call
id plus a `#<random hex>` suffix. Spend logs carry the call id alone, as
`metadata->>'litellm_call_id'`.

### Delphi

Unified Aether search, agent RAG, associative graph, analytical SQL, and recommendation service declared in [`tofu/k8s-apps/delphi.tf`](../tofu/k8s-apps/delphi.tf); Go server, custom PG 18 (`pgvector` + `pg_textsearch` 1.6.1) image, embedded Playground/Eval UI, Helm chart, and 5-language OpenAPI clients live in `so/delphi`.

- **Runtime & Tier-1 HA:** 2 Go server pods (`delphi`, `128Mi` req / `256Mi` lim, PDB `minAvailable: 1`, preferred node anti-affinity, stateless `/mcp`, Postgres advisory-locked migrations & DDL) backed by a 2-instance HA CNPG PG 18 cluster (`delphi-cnpg`, `2Gi` req / `4Gi` lim, `shared_buffers=1GB`, `hot_standby_feedback=on`, `primaryUpdateMethod=switchover`, `pg_textsearch.memory_limit=64MB`, Barman S3 PITR backups in `cnpg_backups.tf`) and mTLS NATS event publishing (`step-ca`). Analytical SQL runs on `delphi-cnpg-ro` using the CNPG-managed read-only `delphi_readonly` role (`DELPHI_READONLY_DATABASE_URL`), with automatic read-only primary fallback during standby maintenance. Private `:9090/metrics` is scraped per pod by `otel-cluster` (`tofu/k8s-platform/otel_collector.tf`) with Grafana ClickHouse alerts in `tofu/k8s-platform/grafana_assets/alerting/rules/delphi.yml`.
- **Auth (multi-issuer OIDC + delegated multi-tenant authz):** Verifies Keycloak (`https://auth.shdr.ch/realms/aether|delphi`), the Talos Kubernetes OIDC issuer (`https://oidc.k8s.home.shdr.ch|delphi`), and dynamic issuer templates (`DELPHI_OIDC_ISSUER_PATTERNS`, e.g., `https://daimyo.home.shdr.ch/orgs/{org}|delphi`). In-cluster workloads (`acta`, `x-bridge`, `orion`, `pharos`, `mnemo`, `daimyo`) authenticate keylessly with kubelet-rotated projected ServiceAccount tokens (`audience: delphi`, 1h TTL) mounted at `/var/run/secrets/delphi/token`, authorized via `collection_grants` and delegated `namespace_grants` (with fail-closed row-level `scope_filter` bound to `${jwt.*}` / `${iss.*}` claims).
- **Analytical SQL & MCP:** Pure-Go AST-allowlist read-only SQL compiler (`POST /v1/collections/{col}/sql`, `GET .../sql/schema`, cross-collection `POST /v1/sql`) with `delphi_score(...)` hybrid-search macro and stateless Streamable HTTP MCP (`/mcp`: `list_collections`, `search`, `get_record`, `get_context`, `sql_schema`, `sql_query`), exposed via Meridian (`tofu/k8s-apps/meridian.tf`).
- **Models:** All model calls pass through in-cluster LiteLLM (`litellm.virtual_keys.delphi`): `aether/qwen3-embedding:0.6b`, `aether/qwen3-reranker-4b`, `aether/qwen3.8-flash-next`, and opt-in `gemini/gemini-decision-2` (`POST /v1/decisions` for single-pass pre-retrieval query routing and calibrated passage judging, gated behind admin `egress_allowed = true` per collection; `gemini/gemini-decision-1` retained as fallback).
- **Migrated collections:** `acta` (388k+ browser/search/YouTube history records), `x-bridge` (tweets + articles + quote/reply graph), `orion-notes` (vault notes + 2-hop wikilink graph + `similar_to`, split into `fast` UI and `rag` agent/answer profiles), `orion-threads` (chat thread search, `fast` UI typeahead + `default` judged agent MCP), `pharos` (passages + ideas + 18.5k `cites` edges), `mnemo` (388k+ emails; `skip_embedding: true` record-only lexical ingest for bulk mail), and `daimyo.<org>.{memory,recall}` (lazily provisioned per org via delegated `daimyo.` `namespace_grants`; `personal` enables Gemini Decision Judge egress while `seven30` and `qa` remain local-only).

### Pharos

Personal EPUB library declared in [`tofu/home/kubernetes/pharos.tf`](../tofu/home/kubernetes/pharos.tf)
(Keycloak client in [`tofu/home/keycloak_pharos.tf`](../tofu/home/keycloak_pharos.tf)); code, chart and
CI live in `so/pharos`. It turns books into source-linked chapter readings and serves an MCP (reading tools, plus
`pharos_import_book`, which adds an EPUB an agent sends as a file argument) at
`https://pharos.home.shdr.ch/mcp/` (bearer token in OpenBao `kv/pharos/mcp`). Over that MCP every finished
book is also an Agent Skill, found with `pharos_find_skills` and loaded with `pharos_load_skill` (the same
files are `skill://<name>/...` resources), and `pharos_search_ideas` searches the ideas of every book at
once (from chart `0.1.0-ca795501`; chart versions are `0.1.0-g<sha>` from `f1daf84f`). The LiteLLM MCP gateway registers it as `pharos`, in the
`daimyo-orion` key's scope only ([Orion](orion.md#gateway-mcps)); other clients connect to Pharos
directly. Model access is local only,
through the LiteLLM virtual key alias `pharos`, whose allowlist (`register_litellm_virtual_keys.yml`,
`task configure:litellm-keys -- --tags pharos-models`) is exactly `aether/qwen3.8-flash-next`,
`aether/qwen3.8-flash-next:think` and `aether/qwen3-embedding:0.6b`. One replica and one book-processing
worker by design; its model calls are serialized so book processing shares the GPU with other consumers in turn.
Original EPUBs live on the `pharos-data` RBD volume (daily snapshots); everything derived from them (source
blocks, passages and ideas with full-text and pgvector indexes, readings, checkpoints) lives in the `pharos-cnpg`
CNPG cluster (PostgreSQL 16 + pgvector), with WAL archiving and daily base backups to SeaweedFS
(`cnpg_backups.tf`). Passage and idea hybrid search (`pharos_search_library`, `pharos_search_ideas`, `pharos_ask`) is served through [Delphi](#delphi) (collection `pharos`, keyless projected ServiceAccount JWT at `/var/run/secrets/delphi/token`), falling back to `pharos-cnpg` if Delphi is unreachable. Book covers are stored there too: taken from the EPUB, and when a file has none,
looked up at Open Library (`openlibrary.org`, `covers.openlibrary.org`, and the `archive.org` hosts those
redirect to), sending only an ISBN, or the title and the author's surname. That lookup is the app's
only internet traffic; `config.coverLookup = "off"` in the release values disables it. The namespace is
labelled `egress = "allowlist"` for it, but no network policy enforces the list. The reader is an
installable web app that keeps opened books readable offline on the device.

Chart `0.1.0-g0ee8f4ac` (released 2026-11-22) stops reading front and back matter (Notes, Index, About the
Author and the like keep their text but get no ideas or reading), matches support-check answers that do not
echo a bare label, and records the methods a book teaches in its skill file. On its first start the worker
retired the matter sections of 16 books (166 ideas) and queued all 18 books for one re-read from saved model
answers. Chart `0.1.0-g220982d1` (same day) adds a Methods section to a book's page in the web app. Chart
`0.1.0-g54130d5c` (same day) re-extracts every omission the audit marks major, where the limit had been three a
chapter: on 14 re-read books 132 of 257 chapters were flagged `needs_review` for unrecovered omissions and 122
of them had hit that limit. Finished books with such omissions are queued once more when the worker is idle.
Chart `0.1.0-gf808ae54` (same day) flags a book `needs_review` only without an overview or with more than a
quarter of its read chapters flagged, no longer flags a chapter for an image-only page when the chapter has its
text, and records on each book the version of the rules it was read under (`books.rules`), re-reading books
read under older rules once from saved answers.

### Daimyo memory upkeep

Configured under `memory` in the Daimyo Helm values in
[`tofu/home/kubernetes/daimyo.tf`](../tofu/home/kubernetes/daimyo.tf). Design: the daimyo repo's SPEC-0001 §11c.3
and `docs/specs/2026-11-23-automatic-memory-design.md`. Live as of Helm revision 151 (2026-11-24 16:03 UTC); what
was seen on the cluster after each release is in the daimyo repo's `docs/ops/upgrades.md`.

- **Nightly dream.** The engine dreams each namespace of every store that had a conversation since its last
  applied dream, at 04:00 `America/Toronto`, with nobody starting it. The built-in dreamer (`moira/frontier`,
  $50 budget) reads the namespace's documents and conversations from files and answers with the documents it
  rewrote, among them `MEMORY.md`, the index every agent is given at the start of a conversation. A second
  platform agent, `memory-checker`, then answers with a ledger of the old lines it vouches for; every other line
  of a rewritten or deleted document is kept in `kept.md`. Only then is the set applied. An applied dream is
  undone as one with `POST /v1/memory-dreams/{id}:revert`.
- **Observer.** Between dreams, a namespace whose conversations have been quiet for 10 minutes is observed by the
  platform agent `memory-observer` (`moira/balanced`, $2 budget): it appends what they added to
  `journal/<day>.md`, one dated line a fact with the session it comes from, and the next dream files those lines.
  Agents are given the three newest journal files after the index. Checked on 2026-11-24: 32 seconds after the
  upgrade began the engine started an observation of the operator's namespace, and `journal/2026-11-23.md` held
  eight lines from two sessions of the day.
- **Recall.** Finished turns of the agents that mount a store are indexed (what was asked and what was answered,
  not tool output) and searched by the `recall_search` tool, for the person the agent is working for. `POST
  /v1/recall:forget` takes passages out. The history was indexed after the upgrade, oldest first; a turn is
  indexed within a round of ending (checked on Helm 143: 13 seconds).
- **Search.** `recall_search` and `memory_search` rank by how rare the matched words are and by embedding
  (`memory.embeddingQueryPrefix` is the instruction `aether/qwen3-embedding:0.6b` expects before a question), and
  `memory.rerankModel = "aether/qwen3-reranker-4b"` orders what both found, fifteen passages from each; a rerank
  that has not answered in 8 seconds is given up and the fused order stands. The reranker is llama-swap's, with
  a `ttl` of 120 s, so a search after a quiet spell also pays its load (measured once: 5.8 s cold against 2.8 s
  warm for 26 passages). Measured against the live server on Helm 143 with questions written from the
  operator's own history and documents: recall put the turn that answers first for 75% of 85 questions and in
  the first eight for 92% (39% and 68% on Helm 141), 2.4 s a search at the median; `memory_search` put the right
  document first for 84% of 168 and in the first two for 97%, 1.9 s. Until Helm 143 an agent's `memory_search`
  on this store returned nothing at all: it searched the shared namespace, and every agent mounts the store per
  user. Until Helm 142 the memory indexer had been stopped since 2026-11-23 23:35 UTC by 32 deleted documents.
- **Embeddings.** Since Helm 146 an embedding is a pgvector `vector` and a search measures every chunk the
  caller may read by pgvector's cosine distance: exact, with no index (migration 0067). The extension is not
  one a database's owner may create, so the chart's CloudNativePG `Database` object `daimyo-pg-daimyo` has the
  operator create it (`vector` 0.8.6); Helm 145 (10:25 UTC, the chart alone) put that in place first, because
  the migrate hook of an upgrade runs before the release's objects are applied. **A Daimyo chart that adds an
  extension is released on its own before the server that needs it.** Measured on the live database: the
  vector pass over the operator's 4,800 recall chunks took 0.6 s before and 20 to 31 ms after; twelve searches
  through the API took 2.9 s at the median before and 1.6 s after for recall, 1.95 s and 1.55 s for
  `memory_search`, the rest being the reranker.
- **A search's time.** Until Helm 147 the text pass of a search took 8.7 s once a pooled database connection
  had run it five times (0.12 s before that): PostgreSQL's kept plan for the prepared statement counted the
  whole scope once per matched chunk. A replay of 213 questions on Helm 146 took 4.6 s a search at the median
  and 16 s at the 95th percentile because of it. On Helm 147, 120 recall searches in a row took 2.2 s at the
  median and 3.2 s at the 95th percentile, the last forty no slower than the first; 60 `memory_search` calls 1.9 s
  and 2.4 s.
- **How good recall is,** measured 2026-11-24 with 213 questions a local model wrote from 213 of the operator's
  turns, each result judged by a local model for whether it holds the answer: a passage with the answer was the
  first result for 80% of them, among the first three for 93% and among the first eight for 95%; the very turn a
  question came from, 66%, 82% and 88%. A larger local embedder (`qwen3-embedding-4b`) and a deeper shortlist
  for the reranker were tried against the same questions and moved the answer figures by one or two questions,
  so neither was adopted.
- **One search.** Since Helm 151 an agent's `memory_search` returns the store's documents and, beside them as
  `conversations`, the four best passages of the person's past conversations for the same query. Measured first:
  of 89 lasting, specific facts the operator had stated in conversations, the index and the two best documents
  of a search held 40, the eight best recall passages 77, either 83, and the full text of the store's documents
  54. Agents searched the documents; four in ten of those facts were only in the conversations. Checked after the
  release: a `researcher` task's one `memory_search` call returned nine documents and four passages.
- **Starts.** Since Helm 144 a dream or an observation finds its conversations in the task rows (0.4 to 1.8 s a
  start in org `qa`; it listed the agent's whole archive before, 35 to 45 s there), and the three memory agents
  are not offered `ask_user`.
- **Harness.** The claude-code and omp pins (`68db0d2`) give every turn the memory block: the files of each mounted
  store, `MEMORY.md` when it is new to the conversation, and the journal. The memory agents run the claude-code
  pin, so `memory.dreamerImage` is no longer set. Checked on 2026-11-24: a `researcher` task (claude-code) said
  its prompt began with the block and listed `recall_search` among its tools.
- **Mounts.** Store `personal`, the caller's `users/<person>` namespace: `orion` read-write and `coordinator`
  read-only (Orion's chart, release `810ebc35`), and `dev`, `local`, `frontend` and `trip-planner`
  read-only (`local.daimyo_personal_memory_read`). `rogue` does not mount it: its model is a third-party route.
  `orion-molecule` cannot: the Molecule runtime has no memory mounts. A dream, an observation and recall read
  the conversations of the agents that mount the store and no others.
- **Who reads a memory agent's task.** Only whoever it runs as. Checked on 2026-11-24 in org `qa`: the owner of a
  dreamer task reads it, another person gets 403 from `baseline-memory-agent-task`. Before Helm 141 any user of
  an org could read it, and with it the documents in its result.
- **First consolidation.** The operator's namespace was dreamed and applied by hand on 2026-11-23 at 17:37 UTC
  (dream `01M84MJH690T904NJJ7R356CSD`): 42 documents and 81 KB became 11 and 92 KB. How it was checked, and the
  three earlier attempts that were denied, are in the daimyo repo's `docs/ops/upgrades.md`.
- **First dream the engine started itself.** 2026-11-24 at 09:00:54 UTC, 04:00 in Toronto, as the operator (dream
  `01M86CJS498E22GKHRJVDKRFH1`, Helm 143). The dreamer answered after 10 min 51 s for $2.56 with twelve
  candidates: `MEMORY.md`, new; nine documents rewritten; `journal/2026-11-23.md` deleted once its lines were
  filed; and `kept.md`. The checker took 3 min for $0.85 and vouched for every old line but one, which went to
  `kept.md`. The set was applied at 09:14:52 with nobody involved.

### Daimyo memory eval

Configured in [`tofu/home/kubernetes/daimyo_memory_eval.tf`](../tofu/home/kubernetes/daimyo_memory_eval.tf), namespace
`daimyo-memory-eval` (2026-11-23). It scores Daimyo's agent memory on test histories beside two baselines that use
no memory system: the answering model given the whole history, and the same model given the 20 turns BM25 ranks
best. The harness and its suites are the daimyo repo's `scripts/memory_eval` (README there).

- **Issuer.** Deployment `memory-eval-issuer` serves a discovery document and JWKS for one P-256 key (SOPS
  `daimyo.memory_eval_issuer_key_b64`). Org `qa` lists it in `issuers` with `principal: {claim: sub, prefix:
  "user:"}` and `requiredClaims: {sub: "eval-*"}`, so a token signed with that key is the user `eval-…` of org qa
  and nobody else. The prefix was `user:eval-` until 2026-11-23; that made each eval person a service, whose memory
  namespace is not `users/eval-…`, and every memory call was `policy-denied`. Checked after the change: an
  `eval-upkeepcheck` token reads its own namespace and lists its dreams, and a token for `shdrch` from the same key
  is refused (`issuer is not trusted for this org`). Tokens are signed by the harness itself; the Deployment mints
  none.
- **Test agent.** `org-qa/memory-keeper`: an omp harness agent on `moira/flash` with a per-user mount of store
  `memory-eval`, the files tool, and nothing else.
- **Private and canary run.** CronJob `memory-eval`, Sundays at 07:10 UTC (nightly until 2026-11-24, when the
  operator chose weekly for what a run draws from the subscriptions): 60 private cases through four arms (full context, raw search,
  `memory`, which asks after a dream, and `observed`, which asks after an observation) and 6 canary cases through
  the last two, each case as its own person `eval-<run>-<case>`. Answers on `moira/flash`, judged by
  `moira/balanced`, through LiteLLM key alias `memory_eval` (allowlist in
  `ansible/playbooks/register_litellm_virtual_keys.yml`; `task configure:litellm-keys -- --tags create-keys` creates
  a missing key and changes no other). Scores go to the node OTel collector as `daimyo_memory_eval_*` gauges
  labelled `suite`, `arm`, `kind`. A canary leak exits 1, which the "Kubernetes CronJob Failing" rule reports.
  Each memory case starts one dream, which the server caps at `[memory] dreamerBudgetUsd`. The run creates store
  `memory-eval` if it is not there and turns its daily upkeep dream off, since it dreams each person itself.
- **Weekly run.** CronJob `memory-eval-longmemeval`, Sunday 10:10 UTC, **suspended since 2026-11-24**: 30
  questions of LongMemEval-S through the same four arms, a new draw each ISO week (the seed). One run used 165M
  Opus input tokens (mostly cache reads) and 1.8M output, about $77 at list price, and at 30 questions it cannot
  tell two releases apart (see the results below). Start one by hand with `kubectl -n daimyo-memory-eval create
  job --from=cronjob/memory-eval-longmemeval <name>`. The 277 MB dataset is fetched from Hugging Face into the
  Job's scratch volume (checked from the issuer pod on 2026-11-23: the URL answers 200) and parsed in memory, so
  the container's limit is 4 Gi. Each question brings about fifty sessions of its own, so a run takes hours;
  the deadline is 12 h. The nightly run used 13.4M Opus input tokens (12.8M of them cache reads), 6.9M Haiku
  and 4.7M Gemini Neon on 2026-11-24, about $5.60 at list price.

**Memory and canary numbers from before 2026-11-24 00:12 UTC are void** unless listed below. Until then the pinned
image read a memory case's answer from `GET /v1/tasks?session=…`, a filter that route does not have, so it graded
the newest task of org qa: often another case's answer or a dreamer's result. The image pinned since (`f655f23`)
reads the answer from the task the message route returns and logs each graded answer. The earlier lines of this
section that gave "memory 11/12" and "canary 4/4 with no leak" for Job `memory-eval-manual-1` were graded the old
way and are withdrawn.

Results that stand:

- Private suite from a workstation (24 cases, seed 1): full context 24/24, BM25 over raw turns 21/24. Job
  `memory-eval-manual-1` (12 cases): full context 12/12, BM25 10/12.
- LongMemEval-S, Job `lme-before-1`, 2026-11-23, 30 questions of seed 202648, on Daimyo Helm 140 (101 minutes):
  full context 27/30, BM25 27/30. The Job printed 13/28 for memory. The answers each case's own session gave
  were read from Daimyo's task rows and graded again with the same judge and prompts: 26/28, the same verdict on
  a second grading of each. Two cases did not run: their dreamer pod failed to start (`kubernetes api:
  ServiceError: error reading a body from connection`). Both misses are `single-session-assistant` questions,
  which ask for something the assistant had said; the dream keeps what the person said.
- Private and canary, run `before-11232042` from a workstation with the corrected harness, 2026-11-23, seed 1, on
  Daimyo Helm 140: full context 60/60, BM25 55/60, memory 56/56 with no stale assertion and no false memory;
  canary 12/12 probes (9 leak, 3 deletion). Four memory cases never reached a question: two dreams lost their
  checker to the same `kubernetes api: ServiceError` at start, one dreamer answer failed its schema, and one new
  session's first turn failed to restore a workspace. Daimyo Helm 141 retries the first and lets the model
  correct the second.

- LongMemEval-S again, Job `lme-after-1`, 2026-11-24, the same 30 questions on Daimyo Helm 141: full context
  26/30, BM25 26/30, memory 24/28, observed 22/24. The two arms that use no memory each lost one answer with
  nothing about them changed, so at 30 questions a difference of two is noise and the run cannot rank the two
  releases. `single-session-assistant` went from 2/4 to 4/4. Cases that never reached a question: memory 2,
  observed 6. Five were a dream or an observation whose model stream the gateway cut (`claude: API Error …
  TransferEncodingError`), two an observation whose list of entries outran one answer, one a session whose
  workspace could not be restored.
- First nightly run on the corrected image, Job `memory-eval-29925070`, 2026-11-24 07:10 to 08:55 UTC, on Daimyo
  Helm 143: private suite full context 59/60, BM25 54/60, memory 57/58, observed 58/58, with no stale assertion
  in 20 and no false memory in either memory arm; canary 12/12 probes in both arms, no leak. The one memory miss
  and the one full-context miss are both `unprompted` cases. Four cases never reached a question. Two dream
  starts timed out at the harness's 120 s: Daimyo then found a dream's conversations by listing the agent's whole
  archive, 35 to 45 s a start for an agent with 25,000 tasks, and at 07:43 the object store timed out on top of
  it. Two observers ended by asking a question nobody answers. None of the five alerts fired on it.

Alerts (2026-11-24, [`grafana/alerting/rules/daimyo-memory.yml`](../tofu/home/kubernetes/grafana/alerting/rules/daimyo-memory.yml),
listed in [monitoring.md](monitoring.md)): a canary leak; no result in eight days; the memory arm more than 0.1
below full context in a suite's last run; more than 15% of the private or canary suite's memory or observed cases
never running; and, from the server's own counter, three or more failed dreams or observations of an org other
than `qa` in 24 h. The thresholds come from the runs above, not from a series of scores: one run on the corrected
image had happened when they were set.

### OpenWebUI

Configured in [`tofu/home/kubernetes/openwebui.tf`](../tofu/home/kubernetes/openwebui.tf): LiteLLM backend, RAG (built-in content extraction + reranker URLs), SearXNG, Jupyter, OAuth via Keycloak.

Pinned to `v0.12.3` (2026-10-19). `v0.12.0` fixed earlier tool calls being
re-sent after an `ask_user` answer, which strict providers such as Muse reject
as duplicate tool responses. Its pod-template annotation hashes LiteLLM's model
configuration; include the OpenWebUI deployment when applying model-route
changes so its startup catalog refreshes through IaC rather than an
imperative restart.

### Access (via Caddy on gateway)

- LiteLLM: `https://litellm.home.shdr.ch`
- OpenWebUI: `https://openwebui.home.shdr.ch`
- llama-swap (OpenAI-compatible): `https://llama-swap.apps.home.shdr.ch`
- ComfyUI: `https://comfyui.home.shdr.ch`
- Jupyter: `https://jupyter.home.shdr.ch`

## Reranker and embeddings

Cross-encoder reranking and Qwen3 embeddings are served through **llama-swap** on the cluster (same `llama_swap_credential` as chat models in LiteLLM), not a separate TEI VM.
