# Upgrading to the next release: AI plumbing

This release rebuilds how Sure sets up and runs AI. AI is now set up on the settings pages
(**Settings → Server AI** and **Settings → Documents**) or in an AI config file, and each household decides which AI features
send its data. An install that changes nothing keeps working: its AI environment variables are
still read, as a deprecated source. The [AI guide](../../hosting/ai.md) describes the new setup.

## Before you upgrade

1. **Let the AI queues drain, then stop the workers.** Stop `web`, wait for `worker` to empty the AI
   queues, then stop `worker`. Stopping the workers alone leaves queued jobs behind, and
   chat's old job (`AssistantResponseJob`) can't run on this release. If one is left, no chat is
   lost: the unanswered chat offers Retry, and the job fails in Sidekiq, where you can delete it.
2. **Back up the database** once both are stopped, so nothing saved since is missing from it
   ([Backups, upgrades and rollbacks](../../hosting/docker.md#backups-upgrades-and-rollbacks)).
   The chat storage migrations move data and can't be undone.
3. **Upgrade through this release**, not past it: old AI job classes and queues are drained by this
   release only.

## AI configuration

**The AI environment variables are deprecated** (`OPENAI_*`, `ANTHROPIC_*`, `LLM_*`, `JEV_*`,
`EMBEDDING_*`, `VECTOR_STORE_PROVIDER`, `EXTERNAL_ASSISTANT_*`, `ASSISTANT_MAX_TOOL_CALL_ITERATIONS`,
`AI_RESPONSE_TIMEOUT`, `AI_LOCAL_CHAT_FIRST` and `CATEGORIZATION_PROVIDER`). They're removed in a
later release.

- **An install configured on the old Self-Hosting page** moves to the new pages the first time an
  AI worker starts. Nothing to do, unless its environment also sets a limit such as `AI_RESPONSE_TIMEOUT`: with no
  endpoint or key variable beside it, it's no longer read, so set it on **Settings → Server AI**.
- **An install configured with environment variables** keeps running on them: each AI worker loads
  them into the database when it starts, and Server AI is read-only with a notice
  naming them. The [table in the AI guide](../../hosting/ai.md#deprecated-environment-variables)
  says what replaced each one. To move off them, either:
  - **use the pages:** start this release once with the variables, then remove them and restart the
    AI workers. The pages take over the endpoints, models and routes the variables set up, with
    every household's settings; or
  - **use a file:** run `bin/rails ai:export_config > ai.yml` on an AI worker, mount it, set
    `AI_CONFIG` to its path and remove the variables
    ([The AI config file](../../hosting/ai.md#the-ai-config-file)).
- **The global token settings became each model's**: `LLM_CONTEXT_WINDOW` → its context window,
  `LLM_MAX_RESPONSE_TOKENS` and `ANTHROPIC_MAX_TOKENS` → its answer limit, `LLM_MAX_ITEMS_PER_CALL`
  → its items per call, `JEV_CONCURRENCY` → the Jev endpoint's parallel requests. Both paths above
  carry the values over.

### Docker Compose with `compose.example.ai.yml`

The AI compose example no longer sets AI variables. It mounts `ai.example.yml` (a release asset
beside it, every line a comment) on the worker, with `AI_CONFIG` commented out, so AI is set up on
the pages. **Swapping your compose file in the same step as the upgrade loses a setup that only
lived in the old file's variables.** In this order:

1. Upgrade with your old `compose.ai.yml`: pull the new image and start it as you do now. The
   worker saves what the old variables set up (Ollama at `http://ollama:11434/v1`, the embedding
   model, the external assistant) into the database.
2. Check **Settings → Server AI**: the providers are there, read-only.
3. Download the new `compose.example.ai.yml` and `ai.example.yml`, copy across anything of your own
   (ports, volumes, secrets), and restart with them. The worker finds no AI variables and hands the
   configuration to the pages, now editable.

If you set `EXTERNAL_ASSISTANT_TOKEN` for the bundled OpenClaw, it's still read as
`OPENCLAW_GATEWAY_TOKEN`'s fallback; rename it when convenient.

## Variables no longer read

These are ignored whatever configures AI, and an AI worker names any it finds at startup:

| Variable | Instead |
| --- | --- |
| `ASSISTANT_TYPE` | Each household's Chat switches, on **Settings → AI features** (`mcp_only` became Chat off). The upgrade saves its value for every household, so remove it only after upgrading |
| `CATEGORIZATION_CONFIDENCE_THRESHOLD` | Each household's value on **Settings → AI features**, under Categories (a preview feature) |
| `CATEGORIZATION_SHADOW_RATE` | The server's share, on **Settings → Server AI**, under Categories (`settings: ai_shadow_rates:` in the AI config file); each household turns comparisons on under Categories |
| `AI_HEALTH_PROBE_TIMEOUT` | None: a check uses its endpoint's own timeout |
| `AI_HEALTH_PROBE_CACHE_TTL` | None: results are kept for 24 hours, with their age |
| `LLM_MAX_HISTORY_TOKENS`, `LLM_SYSTEM_PROMPT_RESERVE` | The model's context window and answer limit |
| `EXTERNAL_ASSISTANT_SESSION_KEY` | None: each chat is its own session on the agent |

## Households and consent

- **Turning on Categories or Merchants now adds the rule that runs it**, unless one exists. Upgrading adds no
  rules: if a feature is on and no rule uses it, its row says so.
- **Each household decides which AI features send its data**, on **Settings → AI features**.
  Upgrading keeps what ran before: background rows are on where an active admin had AI on, a
  member's rows where anyone in the household had it on, and shadow comparisons where the household
  had a shadow rate. Household admins should review the page; members are told.
- **The shadow rate is now the instance's.** An instance with one household keeps that household's
  rate; with several, it starts at 0: set it on **Settings → Server AI**, under Categories.
- **Jev is chosen by the Categories route**, for the whole instance. An instance with one household
  keeps its choice; with several, every household goes back to the LLM until the admin puts Jev
  first in the route. While `CATEGORIZATION_PROVIDER=jev` still configures AI, Jev runs for every
  household and the route is read-only: move off the variables first to change it.
- **Prompt overrides are one per feature.** A household that had two per-provider overrides keeps
  the one for the provider in use; if they differed, that feature's **Prompt** page shows the other until
  it's saved again.

## Sidekiq queues and capsules

AI jobs moved to three lane queues (`ai_interactive`, `ai_prompt`, `ai_background`), and chat got
the `ai_chat` capsule ([Where AI jobs run](../../hosting/ai.md#where-ai-jobs-run-sidekiq-lanes)).

- **A custom `sidekiq.yml` needs the new queues and the `ai_chat` capsule**: copy the shipped one. A
  worker started with the old file leaves chats unanswered, and System health reports "No worker is
  processing the AI queues". Each worker running the AI capsules has `RAILS_AI_MAX_THREADS` more
  threads, for chat.
- **Old queues and job classes run once.** The `ai` capsule still drains `ai_high_priority` and
  `ai_low_priority` for this release, and the old job classes (`AutoCategorizeJob`,
  `AutoDetectMerchantsJob`, `EnhanceProviderMerchantsJob`, `WorkerAiHealthCheckJob`) still run a job
  already queued under them and hand its work to `Ai::GenerationJob`. Both go in the next release.
- **Several workers on one local model host:** set `RAILS_AI_MAX_THREADS=0` on all but one.

## Data and API

- **Chat storage moves onto RubyLLM's persisted chat.** Five migrations split tool rounds into the
  shape RubyLLM replays and drop the old `tool_calls` table and several `messages` and `chats`
  columns; the data move is irreversible. Stop the workers and back up first. The API keeps its
  fields.
- **The API's `model` parameter** on chats and messages is accepted and ignored: the chat route
  chooses the model, and `model` in the response says which one served the turn.
- **Usage history is renamed by feature.** `llm_usages.operation` values become the feature keys:
  `auto_categorize` → `categorize`, `auto_detect_merchants` → `detect_merchants`,
  `enhance_provider_merchants` → `enhance_merchants`, `suggest_bill_setup` → `bill_setup`, and
  `process_pdf`, `process_pdf_vision` and `extract_bank_statement` → `extract_pdf`. Update your own
  queries; the rename can't be undone. The table now has a row per request: group by
  `COALESCE(call_id, id)` to count calls.
- **Documents.** Each vector size has its own chunks table: the upgrade renames
  `vector_store_chunks` by its size (`vector_store_chunks_1024`, say). A custom OpenAI-compatible
  server no longer gets OpenAI's vector store by default: if your proxy serves OpenAI's Files and
  Vector Stores APIs and you use document search through it, set the store on **Settings →
  Documents** (or `VECTOR_STORE_PROVIDER=openai` while on the variables).

## Moved pages

- The AI sections of **Settings → Self-Hosting** moved to **Settings → Server AI** and **Settings → Documents**.
- LLM Usage is now **Usage history**, on **Settings → AI features**, and each prompt is on its feature's row
  there. `/settings/llm_usage` and `/settings/ai_prompts` redirect for one release; update bookmarks.
- **Classifier** opens from **Tune** on **Settings → Categories** and **Settings → Merchants**. Its address is the same.
- **MCP** is now **Connected agents**, for every member. Its address is the same.

## Docs elsewhere

docs.sure.am, the wiki and the Render templates are being updated to match; until then, this
repository's [AI guide](../../hosting/ai.md) is current.
