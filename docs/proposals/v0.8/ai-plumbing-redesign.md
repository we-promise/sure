# Sure — AI plumbing redesign

Status: proposal, updated after the RubyLLM spike · Target: `we-promise/sure` (`origin/main` @ `a6767e931`; later commits to `5ed910330`, after v0.7.6, and the open #3422 and #4628 checked for impact) · 2026-10-28, updated 2026-11-01

Audience: the Sure dev team. This document describes the structure the AI layer is moving to and
the pull requests that get it there (section 19).

**Summary.** Each AI feature in Sure resolves its own provider, builds its own prompt, parses its
own output and records its own usage, and the copies have drifted (section 1). This plan puts
every AI call on one path:

- **Configuration in the database:** endpoints, their models and one ordered model list per
  feature, loaded from `AI_CONFIG` for config as code. The old AI ENV keeps working for a
  deprecation period.
- **One router:** every feature asks it for a model, or for the reason none is available. The
  ordered list covers failover and escalation to a bigger model.
- **One shape for every call:** thin transports over `ruby_llm`, one `Ai::Generation` file per
  feature, ERB prompt files, one job, one error taxonomy, instrumentation as subscribers.
- **Chat first:** no model call on a web thread; one gate per local host, sized from its server,
  where chat interrupts background work.
- **Consent per feature:** a family AI features page with each feature's data manifest, the
  family's own keys, models and routes, spending limits, and a member switch.

Delivery is a RubyLLM spike (done, [`rubyllm-spike-report.md`](rubyllm-spike-report.md)) and then
eight PRs, the first in five parts, each replacing code outright (section 19). Related documents and terms are in
section 21.

**Product decisions and technical limits.** The RubyLLM spike (PR 1,
[`rubyllm-spike-report.md`](rubyllm-spike-report.md)) sorted the plan's choices into product
decisions, which are Sure's to make, and technical limits, which a server, gem or protocol
imposes. Its decisions register gives the evidence for and against each product decision, and lists
the ones with no evidence yet, this plan's own design choices included. None of
them is final, and neither is any line of section 20: an "out of scope" line is a product
decision too. Where the spike found that something the plan presented as a limit is a choice,
the section says so.

## 1. What exists today (evidence)

Each AI capability brought its own provider resolution, prompt, output parsing, usage
recording and failure policy. The duplication is real and has already drifted.

| Concern | Where it lives today | Copies |
|---|---|---|
| Provider resolution | `Provider::Registry.preferred_llm_provider`, `llm_provider_order`, `Assistant::Provided#get_model_provider`, `Family#resolved_categorization_provider` / `#shadow_categorization_provider`, `Chat.default_model`, `Eval::ProviderFactory`, `AiHealth#load_llm_status` | 7, with 23 call sites and 87 test stubs |
| "Is AI available?" | `User#ai_available?`/`#ai_enabled?`, `BillsHelper#bills_one_shot_ai_available?`, `FamilyMerchantsController` (`get_provider(:openai).present?`), `Rule::Registry::TransactionResource#auto_*_enabled?`, `PdfImport#process_with_ai`, `Api::V1::BaseController#require_ai_enabled` | 7+ |
| Structured-output workers | `Provider::{Openai,Anthropic}::{AutoCategorizer, AutoMerchantDetector, ProviderMerchantEnhancer, BillSetupSuggester, PdfProcessor, BankStatementExtractor}` | 12 classes, ~3,200 lines |
| Usage + cost | `Provider::Openai::Concerns::UsageRecorder`, `Provider::Anthropic::Concerns::UsageRecorder`, `Provider::Openai#record_llm_usage`, `Provider::Anthropic#record_llm_usage` | 4 |
| Langfuse | `create_langfuse_trace` / `log_langfuse_generation` / `upsert_langfuse_trace` in both providers, `span&.end` in every worker | 2 + 12 |
| JSON recovery (`<think>` tags, fenced JSON) | `parse_json_flexibly` / `strip_thinking_tags` per OpenAI worker | ~5 |
| AI settings | 54 AI ENV variables. "ENV > Setting > default" is re-implemented in 68 methods and 41 view reads. The web and worker processes resolve them separately, so a value the UI shows can differ from the one jobs use. | many |
| LLM calls on web threads | smart-fill and smart-configure, non-PDF embedding in `ImportsController`, MCP `import_bank_statement` and `search_family_files`, health probes | 5 paths |
| Health probes | `AiHealth::Probe` builds its own `OpenAI::Client` / `Anthropic::Client` | separate code path from production calls |

Since #4239, `Insight::BodyWriter` is a deterministic i18n template, so insights make no LLM call.
The only AI in insights is "Dig in with AI", which opens a chat.

Drift bugs this has already produced (verified in the code):

1. **`FamilyMerchantsController#index`** decides `@llm_available` from `get_provider(:openai)` only,
   so on an Anthropic-only install the merchant enhancement button is hidden even though
   `ProviderMerchant::Enhancer` routes to Anthropic.
2. **Usage on failure is inconsistent**: `Provider::Anthropic::BillSetupSuggester` calls
   `record_usage_error`; `Provider::Openai::BillSetupSuggester` does not. Failed OpenAI bill
   suggestions don't appear on the LLM usage page.
3. **Failure policy is inconsistent**: `Family::AutoCategorizer` raises `Error`,
   `Family::AutoMerchantDetector` raises a bare `RuntimeError` when unconfigured and returns `0`
   on provider failure, and `ProviderMerchant::Enhancer` skips the failed batch without logging it.
4. **Consent is checked per feature**: bills check `Current.user.ai_enabled?`, while PDF import,
   merchant enhancement and rule-driven categorization don't check consent at all.
5. **Embeddings ignore Settings**: `VectorStore.embedding_uri_base` falls back to
   `ENV["OPENAI_URI_BASE"]` but not to `Setting.openai_uri_base`, unlike every other AI setting.
6. **Health probes test a different code path**: `AiHealth::Probe` constructs clients itself, so a
   probe can pass while a production call fails (for example on extra headers, request timeout
   or session headers that only `Provider::Openai#initialize` applies).
7. **Interactive calls aren't prioritised**: with `RAILS_AI_MAX_THREADS=1`, a multi-minute batch
   job that's already running blocks chat (chat waited 56–104 s on one instance).
   `Bills::SmartConfigurationsController#show` calls the LLM inside the web request and competes
   for the same local model.
8. **Shadow runs are a categorization-only special case**: `Family#shadow_categorization_provider`
   and `Family::AutoCategorizer#run_shadow` call the other provider synchronously inside the
   primary job, which doubles the time the AI thread is held, and record it under the same
   operation, so its cost can't be told apart.

Other facts the design depends on:

- **Anthropic skips the proxy**: the `anthropic` SDK uses `Net::HTTP`, which reads only
  `HTTP_PROXY`, even for HTTPS. Pipelock setups that set only `HTTPS_PROXY` send Anthropic calls
  direct.
- **Model acceptance**: native OpenAI chat accepts only some model prefixes. With `o4-mini`, chat
  is offered and every turn fails, while categorization works.
- **Jev** sends one request per transaction on an 8-thread pool inside the Sidekiq thread.
- **The AI-cache reset**: changing `openai_model` in the UI clears every family's AI cache. ENV,
  Anthropic and `LLM_PROVIDER` changes don't.

## 2. Who the AI layer serves

The router and the sequencer exist to make AI work for four kinds of people. Every design choice
below traces back to one of these needs.

**Family admin**

- F1. Turn AI on or off, per feature, for the family, and turn it off for a member.
- F2. Know where the family's data goes, local or cloud, and keep it local if they choose.
- F3. Have categories and merchants filled in automatically, and fix them easily.
- F4. Be told when AI isn't working, rather than finding broken features.
- F5. Choose the chat mode, built-in or external, or turn chat off.

**Home lab with a local LLM**

- H1. Choose per feature which model runs it, local or cloud: a small model for background work,
  a big one for chat, an embedding model for documents, possibly on two servers.
- H2. Never overload the local hardware (GPU or CPU) shared by their model servers, and have chat
  go first.
- H3. Keep config as code, so it can be rebuilt.
- H4. See whether each model is up, what it can do and how fast it is.
- H5. Allow slow models long timeouts.

**Multi-tenant admin**

- M1. One set of keys and endpoints for many families, which families can't change.
- M2. Fairness: one family's 10,000-row import doesn't stall another family's chat.
- M3. Stay within provider rate limits, and fail over when a provider is down.
- M4. See usage and cost per family.
- M5. Keep a record of what data each feature sends, with consent recorded.
- M6. Upgrades that come with migrations and release notes.
- M7. Let a family bring its own key for a cloud endpoint, so its usage is billed to its own
  account and one family's quota or key problem doesn't affect another (#3037).

**User**

- U1. Chat that streams quickly and isn't stuck behind background work.
- U2. Opt out of AI personally, chat included, without affecting other members.
- U3. Features that work, or say clearly that they're unavailable. Never a stack trace.
- U4. Know when AI made a change, and undo it.

| Need | Served by |
|---|---|
| F1, U2, M5 | Two-level consent with a data manifest per feature, and a member switch only an admin can turn off (section 6; the family level in PR 7) |
| F2 | The family's own routes; each endpoint is marked local or cloud (sections 4, 6; 7c) |
| F3, U4 | Domain provenance (`source: "ai"`) and enrichment locks, unchanged |
| F4, U3 | `Ai::Availability` reasons, `Ai::AffordanceComponent` and the "AI unavailable" notice (sections 5.4, 16) |
| F5 | The family's chat mode, and chat's switch on the AI features page (section 6) |
| H1 | Endpoints with several models, each marked local or cloud, and one ordered model list per feature (sections 4, 5) |
| H2, U1 | The sequencer: a gate per local host sized from the server, lane order, and chat interrupting background work (section 11) |
| H3, M1 | The `AI_CONFIG` file, loaded into the database (section 4) |
| H4 | Probe jobs per model, and the health page (section 13) |
| H5 | `timeout_seconds` per endpoint |
| M2 | Small batches that re-enqueue at the back of the queue, so families take turns (section 11) |
| M3 | No gate on cloud endpoints, 429 backoff, failover and escalation in the model list |
| M4 | `llm_usages` per family and feature, with a correlation id (section 10) |
| M6 | Section 18 |
| M7 | `AiEndpointCredential`: a family's own key for one cloud endpoint, used for that family's calls, with down marks per key; family routes; monthly spending limits per endpoint, per family and on a family's own keys (sections 4.2, 5.4) |

## 3. Target shape

One namespace, `Ai::`, under `app/models/ai/`, plus four ActiveRecord models for configuration.
This follows conventional Rails structure: rich models and POROs in `app/models`, concerns for
shared behaviour, thin RESTful controllers, ActiveJob for slow work, ActiveSupport::Notifications
for cross-cutting instrumentation.

```
app/models/ai.rb                         # Ai.available?, Ai.availability — the façade
app/models/ai_endpoint.rb                # AR: one connection (protocol, URL, encrypted key, flags)
app/models/ai_model.rb                   # AR: a model on an endpoint, with its capabilities
app/models/ai_route.rb                   # AR: one entry in a feature's ordered model list, with optional overrides
app/models/ai_endpoint_credential.rb     # AR: a family's own key for one cloud endpoint
app/models/family/ai_settings.rb         # concern: every family AI setting, kept out of family.rb
app/models/ai/
  config.rb                              # per-process cache of the three tables + instance values
  config_file.rb                         # loads AI_CONFIG into the tables at boot (AI workers only)
  legacy_env_config.rb                   # deprecated: reads the old AI ENV as a generated config file
  preset.rb                              # reads config/ai/presets/*.yml
  consent.rb                             # family consent per row, the member switch, the user switch
  router.rb                              # THE resolution path
  routes.rb                              # THE routing table (feature → lane, needs, consent, data sent)
  plan.rb                                # Data: feature, lane, ordered candidate routes
  route.rb                               # Data: endpoint, model, transport, json_mode, prompt, key and whose key
  availability.rb                        # Data: available? + reason (for no-AI UI)
  result.rb                              # Data: success/failure wrapper
  error.rb                               # error taxonomy
  sequencer.rb                           # route choice and lanes; one gate per local host (section 11)
  prompt.rb                              # file-backed prompts + family overrides
  schema.rb                              # JSON-Schema → coercion/validation
  generation.rb                          # base class for structured-output features
  requester.rb                           # the domain side of a feature: rebuild, generate, apply (section 8.1)
  requesters.rb                          # feature key → requester class registry
  batch.rb                               # slices items by batch_size and tokens (was Provider::Openai::BatchSlicer)
  judgement.rb                           # base class for typed-decision features (Jev)
  conversation.rb                        # chat: Sure's driver steps a RubyLLM agent through a turn (section 8.4)
  conversation/
    chat_agent.rb                        # RubyLLM::Agent for chat: tool options only; the route supplies the rest
    sure_tool.rb                         # an Assistant::Function as a RubyLLM::Tool, carrying the job's lane
  comparison.rb                          # AR: primary vs shadow output, any feature
  transport/                             # thin adapters over RubyLLM (section 7)
    base.rb
    compatible.rb                        # chat completions or Responses API; embeddings; vector stores
    anthropic.rb                         # Messages API, forced tool_use for structured output
    jev.rb                               # judge only
    http.rb                              # one place clients are built: timeout, proxy, headers
    gate_instrumenter.rb                 # RubyLLM's instrumenter: holds the host's gate per request
  generations/                           # ONE small declarative file per feature
    categorize_transactions.rb
    detect_merchants.rb
    enhance_merchants.rb
    read_pdf.rb
    extract_bank_statement.rb
    suggest_bill_setup.rb
  judgements/
    categorize_transaction.rb
  instrumentation/
    usage_subscriber.rb                  # → LlmUsage
    langfuse_subscriber.rb               # → Langfuse
    debug_log_subscriber.rb              # → DebugLogEntry
    comparison_subscriber.rb             # → Ai::Comparison (shadow runs)
config/ai/presets/                       # one YAML file per provider
  openai.yml  anthropic.yml  gemini.yml  openrouter.yml  llama_cpp.yml  ollama.yml  jev.yml  jev_local.yml  mistral.yml  cohere.yml
config/ai.example.yml                    # documented example of the AI_CONFIG file
app/prompts/                             # every prompt, one home: <name>/instructions.txt.erb + input.txt.erb; instructions.<locale>.txt.erb for translations
app/jobs/ai/generation_job.rb            # generic, lane-aware, batch-yielding, cancellable
app/jobs/ai/shadow_job.rb                # a shadow run, on ai_background
app/jobs/ai/probe_job.rb                 # health probe for one model
app/jobs/ai/tool_job.rb                  # runs an AI-dependent MCP tool in the ai capsule
app/models/recurring_transaction/suggestion.rb   # AR: one smart-fill or smart-configure request, cancellable
app/mailers/ai_consent_mailer.rb         # tells members when a background feature is turned on (PR 7)
test/support/ai_test_helper.rb           # with_ai_routes, without_ai, stub_ai, with_ai_capsule
app/controllers/concerns/ai_feature_guard.rb
app/controllers/settings/ai/*.rb
lib/rubocop/cop/sure/*.rb
```

`Provider::Jev` and the structured-output parts of `Provider::Openai` and `Provider::Anthropic`
are removed in PR 2, and the rest of those two in PR 6 (section 19). `Provider::Registry` keeps its non-AI concepts: exchange rates, securities,
property valuations and Plaid.

### Four families of intelligent behaviour

| Family | Primitive | Base class | Transports | Engines outside the plumbing |
|---|---|---|---|---|
| 1. Generation | `transport.generate(request)` → structured JSON; `transport.converse(request, &stream)` → chat with tools | `Ai::Generation`, `Ai::Conversation` | `compatible`, `anthropic` | — |
| 2. Judgement | `transport.judge(state:, questions:)` → `DecisionSet` | `Ai::Judgement` | `jev` | — |
| 3. Embeddings | `transport.embed(texts)`, or an OpenAI vector store | used by `VectorStore` | `compatible` | pgvector, Qdrant |
| 4. Ruby ML / heuristics | — | **not part of the AI layer** | — | Bayes, TF-IDF, transfer SQL, recurring clustering, insight generators |

Family 4 doesn't go through the AI path. It has no transport, consent, cost, trace, sequencer gate
or prompt. These engines stay ordinary domain models, and the router never names them. The
classifier settings page (`Settings::ClassifiersController`, #4310) stays outside `Settings::Ai`.

**The domain model owns the fallback order. The AI layer only answers "is an external model
available for this feature, and which one?":**

```ruby
# Family::AutoCategorizer (domain): rules → Bayes → AI for whatever is left
remaining = Family::BayesCategorizer.new(family).classify_and_apply(ids)   # local, always runs
if Ai.available?(:categorize, family:)
  Ai::GenerationJob.perform_later(:categorize, { ids: remaining, family_id: family.id })
end
```

`Ai.available?` is false on an install with AI off, even though categorization still works
locally. Provenance stays in the domain (`enrich_attribute source: "ai"` vs `"bayes"`).

## 4. Configuration

### 4.1 One source of truth, three setups

All instance-wide AI configuration lives in three tables (`ai_endpoints`, `ai_models`,
`ai_routes`) and a few `Setting` fields. The fourth AI table, `ai_endpoint_credentials`, holds
family keys, which are family data (section 4.2). Every process reads the same rows, so the web and the
worker always agree. That removes the "ENV on web vs worker" problem rather than reporting it.

| Setup | Who | How it's configured |
|---|---|---|
| 1. No AI | Anyone | Nothing. No endpoints, so every feature is `:not_configured` and Sure works without AI (section 16). |
| 2. Simple | A self-hoster | Settings → AI → Endpoints. Pick a preset, paste a key, and the preset fills in the URL, models and default routes. |
| 3. Complex | A home lab or a multi-tenant admin | One YAML file, `AI_CONFIG=/config/ai.yml`, on each worker container that runs the AI capsules. Loaded into the tables at boot. The instance-wide AI pages become read-only and say "Set by the AI config file". |

The rule is all or nothing. When a config source outside the database is present (`AI_CONFIG`,
or the deprecated AI ENV from section 4.5), it owns every instance-wide AI value; otherwise the UI
owns them. There are no per-field locks and no precedence chain.

**Only processes that run the AI capsules load config from outside the database.** The worker's
ENV is what AI jobs read today, so every setup where AI works today has its config on the worker,
whatever the deployment: compose, Helm, quadlets or bare metal. The web container reads the rows
and never loads config, so it doesn't matter which container boots first, how many web replicas
run, or whether the web container has the file or the ENV at all.

Family settings (section 6) are always set in the UI by the family admin. Neither ENV nor the
config file overrides them.

### 4.2 Endpoints and models

```ruby
# app/models/ai_endpoint.rb
class AiEndpoint < ApplicationRecord
  PROTOCOLS = %w[compatible anthropic jev].freeze

  has_many :ai_models, dependent: :destroy
  encrypts :api_key, :extra_headers, :agent_settings     # text columns; the last two hold JSON
  serialize :extra_headers, coder: JSON
  serialize :agent_settings, coder: JSON

  enum :location, { local: "local", cloud: "cloud" }
  enum :json_mode, { auto: "auto", strict: "strict", json_object: "json_object", none: "none" }, prefix: true

  validates :name, presence: true, uniqueness: true
  validates :protocol, inclusion: { in: PROTOCOLS }
  validates :base_url, url: true, allow_blank: true
  validate  :https_for_cloud   # cloud endpoints need https; local ones may use http on a private network
  validates :timeout_seconds, numericality: { greater_than: 0 }

  after_commit { Ai::Config.expire }
end

# columns: name, protocol, preset, base_url, api_key, extra_headers, location, timeout_seconds,
#          json_mode, responses_api (bool), vector_store (bool), agent (bool), agent_settings,
#          parallel_requests (local endpoints and jev: the server's parallel slots; jev default 8)
```

```ruby
# app/models/ai_model.rb
class AiModel < ApplicationRecord
  CAPABILITIES = %w[tools vision documents ocr thinking streaming structured_output embedding judge calibrated_confidence].freeze

  belongs_to :ai_endpoint
  has_many :ai_routes, dependent: :destroy

  validates :name, presence: true, uniqueness: { scope: :ai_endpoint_id }
  validate  :capabilities_known

  def capable?(*needed) = needed.all? { capabilities.include?(_1.to_s) }

  after_commit { Ai::Config.expire }
end

# columns: ai_endpoint_id, name, capabilities (string[]), context_window, max_output_tokens,
#          batch_size, embedding_dimensions (embedding models only), input_cost_per_mtok,
#          output_cost_per_mtok
```

```ruby
# app/models/ai_route.rb
class AiRoute < ApplicationRecord
  belongs_to :ai_model

  validates :feature, inclusion: { in: Ai::Routes::MATRIX.keys.map(&:to_s) }
  validates :position, uniqueness: { scope: :feature }

  # json_mode: an override for this entry only; nil means the endpoint's own value.
  def json_mode = super || ai_model.ai_endpoint.json_mode

  # prompt: an app/prompts file name for this entry, without locale or .txt.erb; nil means the
  # feature's default prompt. Precedence is in section 8.3.
  validate :prompt_file_exists

  # reasoning_effort: one lowercase word sent as the model's reasoning effort for this entry only
  # ("low", "high", "xhigh"...); nil sends nothing and leaves the provider's default (#3605).
  validates :reasoning_effort, format: { with: /\A[a-z]+\z/ }, length: { maximum: 16 }, allow_nil: true
  validate  :reasoning_needs_thinking   # only on a model that declares the thinking capability

  after_commit { Ai::Config.expire }
end

# columns: feature, position, ai_model_id, json_mode (nullable), prompt (nullable),
#          reasoning_effort (nullable)
```

```ruby
# app/models/ai_endpoint_credential.rb — a family's own key for one instance endpoint (#3037)
class AiEndpointCredential < ApplicationRecord
  belongs_to :family
  belongs_to :ai_endpoint
  encrypts :api_key

  validates :api_key, presence: true
  validates :ai_endpoint_id, uniqueness: { scope: :family_id }
  validate  :cloud_endpoint   # a local server's key belongs to the operator; agent endpoints too
end

# columns: family_id, ai_endpoint_id, api_key, check_result, checked_at
# 7c also adds ai_family_models (on the credential), ai_family_routes and their entries, and
# families.ai_operator_cost_cap / ai_own_cost_cap; 7b adds ai_endpoints.monthly_cost_cap
```

**A family's own keys, models and routes.** The super admin decides the endpoints and each
feature's default route. A family admin may add its own key for any cloud endpoint that isn't an
agent, add its own models on those endpoints, and customise any feature's route (calls by
@josh-sanders, 2026-12-08 and 2026-12-12; delivered in 7c):

- **Which route.**
  - A feature the family hasn't customised uses the super admin's route.
  - A customised route is the family's own ordered list, drawn from the operator's models and
    the family's models. It is never saved empty.
  - "Off" is an explicit choice, shown as "Not configured", with a warning that the AI features
    page (section 6) is where features are turned off.
  - `embed` and the shadow routes stay on the super admin's route until 7e (section 5.5).
- **Which key a call uses.**
  - A family model always runs on the family's own key, never on the operator's.
  - An operator model runs on the family's key if the family has one on that endpoint, otherwise
    on the endpoint's own key, which a super admin may set or leave blank.
  - A call with no key is still sent: some gateways' free models and most local servers need
    none. A paid endpoint answers 401 or 402, and the down mark on that key (section 5.4) skips it
    for every family without a key of its own, while a family that brought one isn't affected.
    That's how an operator makes families pay for a paid model: list it with no key.
  - An entry is never retried on another key.
- **The family's models.**
  - A family chooses its models on its own keys, because it pays for them. A model may have no
    price.
  - Capabilities come from RubyLLM's registry where it lists the model, otherwise the family
    admin ticks them, as a super admin does for a local model. Ticks are facts about the model,
    not permissions.
  - Only a super admin adds a local model.
- **Families may use any of the operator's models.** No per-model switch decides which models a
  family may route. The operator limits spend instead. An operator who wants an expensive model
  held tighter puts it on a second endpoint with the same URL and key, and limits that endpoint.
  With the super admin's route `[anthropic/haiku, kilo/free, openrouter/free]` and no key on
  haiku:

  | Family sets | The family's route for that feature |
  |---|---|
  | nothing | haiku (tried with no key, then marked down), kilo/free, openrouter/free |
  | a Kilo key, its own `kilo/openai-gpt`, and the route `[kilo/openai-gpt]` | kilo/openai-gpt only, on the family's key |
  | an OpenRouter key, its own `openrouter/deepseek`, and the route `[openrouter/deepseek, kilo/free]` | openrouter/deepseek on the family's key, then kilo/free on the operator's |
  | an Anthropic key only | haiku on the family's key, kilo/free, openrouter/free |
- **Spending limits** (call by @josh-sanders, 2026-12-12). There are three optional monthly limits
  in US dollars, on `llm_usages.estimated_cost`:
  - per endpoint, on everyone's spend on the operator's key (`ai_endpoints.monthly_cost_cap`,
    7b);
  - per family, on that family's spend on the operator's keys, one total across endpoints
    (`families.ai_operator_cost_cap`, set by a super admin);
  - the family's own limit, on its spend on its own keys (`families.ai_own_cost_cap`).

  How they apply:
  - Once a limit is reached, the router drops the paid entries it covers (`:cost_cap_reached`),
    and free ones keep running.
  - A model is free only when priced at $0 explicitly, on the model or in RubyLLM's registry. A
    model with no price stops, because its spend can't be counted.
  - A limit is checked before a call, so it can overshoot by one call or batch.
  - Spend isn't predicted: RubyLLM's `count_tokens` covers only the input, only on some
    providers, and costs a request.
- **Who sees spend.**
  - The super admin sees the spend per endpoint, and each family's spend on the operator's keys.
    The super admin never sees a family's keys or its spend on them.
  - The family sees both of its totals and every limit that applies to it, and gets the
    limit-reached message, which names the limit and the reset day.
- **Down marks per key.** A 429 or 401 on a family's key marks only that key (section 5.4), so
  one household's quota never blocks another.
- **Usage.** `llm_usages` gains `family_key` (boolean), so the usage page shows which calls the
  operator paid for.
- **Never in config.** Family keys are family data. `AI_CONFIG` and the deprecated ENV never
  contain them, and loading either never touches them.

**Three protocols.** A protocol is what the transport speaks, not who runs the server:

| Protocol | Covers |
|---|---|
| `compatible` | The OpenAI API: OpenAI itself, Gemini (through its OpenAI-compatible API), OpenRouter, LiteLLM, llama.cpp, Ollama, vLLM, LM Studio, embedding servers, and the external assistant |
| `anthropic` | Claude, through the native Messages API. Its OpenAI-compatible layer drops features. |
| `jev` | Jev, and anything else that speaks its decisions protocol |

**Flags on `compatible` endpoints:**

- `responses_api`: use the Responses API (strict JSON schemas, `previous_response_id`) instead of
  chat completions. The OpenAI preset sets it. Today's `OPENAI_SUPPORTS_RESPONSES_ENDPOINT` is
  this flag, set by hand.
- `vector_store`: the endpoint offers OpenAI-style vector stores, which the `embed` route can use
  (section 5.5). The OpenAI preset sets it.
- `agent`: the endpoint is an external assistant. Sure sends the chat history with no tools, adds
  the agent headers from `agent_settings` (agent id, session key, the family id header, allowed
  emails), and streams back text. Only `chat` can route to it, and only for families whose chat
  mode is external (section 5.6).

**Capabilities belong to models.** One endpoint serves several models (Opus, Sonnet and Haiku on
one Anthropic key; a chat model and an embedding model on one llama.cpp host), and each model can
do different things. Presets fill in capabilities for known models. For local models the admin
ticks them, and the probe job checks them (section 13). This replaces the native OpenAI model
prefix allow-list: a model is a candidate for a feature only if it declares what the feature
needs, and the probe catches a declaration that's wrong.

**Tuning lives where it applies.** Request timeout and JSON mode are per endpoint, and so is
`parallel_requests`: the size of the Jev transport's request pool (section 7), and for a local
endpoint the server's parallel slots, which size its host's gate (section 11; llama.cpp reports its
own). Context window,
output tokens and batch size are per model, because a small local model needs smaller batches.
A route entry may override `json_mode`, name its own `prompt` file and set a `reasoning_effort`,
for that entry only, so the same model can run with different settings in different routes: a
small model can be given a shorter prompt (sections 8.2, 8.3), and a reasoning model can think
little for `categorize` batches and hard for chat.

**Reasoning effort** (#3605) is per route entry, not global, because the right effort depends on
the work. There's no allowlist: which values a model accepts varies (`gpt-5.4-nano` accepts
`xhigh` and rejects `minimal` and `max`), so any single lowercase word is passed through, and a
value the model rejects comes back as a 400 that the transport's fallback handles (section 7).
Only the `compatible` transport sends it; the Anthropic transport ignores it for now (section 20). The global `llm_context_window`,
`llm_max_response_tokens` and `llm_max_items_per_call` settings go away.

### 4.3 Presets

A preset is a YAML file. Adding a provider means adding a file and a test fixture, with no Ruby.

```yaml
# config/ai/presets/anthropic.yml
name: Anthropic
protocol: anthropic
base_url: https://api.anthropic.com
location: cloud
models:
  - name: claude-sonnet-4-6
    capabilities: [tools, vision, thinking, streaming, structured_output]
    context_window: 200000
  - name: claude-haiku-4-5
    capabilities: [tools, vision, streaming, structured_output]
    context_window: 200000
default_routes:
  chat: claude-sonnet-4-6
  categorize: claude-haiku-4-5
```

```yaml
# config/ai/presets/llama_cpp.yml
name: llama.cpp
protocol: compatible
location: local
json_mode: auto
timeout_seconds: 300
context_probe: llama_cpp_props   # the probe reads the loaded context from /props (section 13)
model_defaults:
  capabilities: [streaming, structured_output]
  batch_size: 10
```

```yaml
# config/ai/presets/jev_local.yml — a self-hosted server speaking Jev's protocol
name: Jev (self-hosted)
protocol: jev
location: local
timeout_seconds: 60
parallel_requests: 1          # one GPU; raise it to match the server's own parallel slots
model_defaults:
  capabilities: [judge]       # no calibrated_confidence until the admin has checked it (section 6)
```

The cloud `jev` preset keeps `parallel_requests: 8`, and its model declares
`[judge, calibrated_confidence]`.

The settings page offers every preset when an admin adds an endpoint. The config file can name a
preset and override any field. The merge rules:

- A scalar field in the config entry replaces the preset's.
- `models:` in the config entry replaces the preset's model list; without it, the entry gets the
  preset's models. Each listed model takes the preset's `model_defaults` for anything it leaves
  out.
- `default_routes` apply only in the UI, and only to features that have no route yet, when an
  admin adds an endpoint. The config file never uses them: its `routes:` is the whole routing.

If the RubyLLM spike is adopted (section 19), a preset's model list can be seeded from RubyLLM's
model registry. The registry can lag the providers: in 2.1.1 it still listed a Veo model Google
had retired, so a seeded list is a starting point, not a source of truth.

**What the spike found about presets:**
- **LM Studio** goes `strict` → `none` and skips `json_object`, which it refuses with a 400.
- **Reasoning effort `none` maps per preset.** llama.cpp ignores `reasoning_effort` and needs
  `thinking_budget_tokens: 0` (or `chat_template_kwargs: {enable_thinking: false}`); Ollama's
  hybrid models and OpenRouter honour `none`; gpt-oss can't stop reasoning at all. Settings a
  server can't honour are accepted silently, so the probe checks effort the way it checks JSON
  mode: by looking for reasoning in the answer. OpenRouter's "reasoning is mandatory" 400 for
  some models isn't a JSON-mode rejection, and the `auto` chain mustn't read it as one.
- **llama.cpp OCR models need `--special`.** Without it, llama-server drops special tokens from
  the text, and an OCR model's table tags (`<tr>`, `<td>`) with them, so table cells arrive
  joined (`24.5039,975.50`). With it, the end-of-sequence token arrives too and is stripped.

### 4.4 The config file

```yaml
# /config/ai.yml, pointed to by AI_CONFIG
endpoints:
  - name: gpu
    preset: llama_cpp
    base_url: http://llm:8080/v1
    models:
      - name: qwen3-8b
        capabilities: [tools, streaming, structured_output]
  - name: embed                            # same host as gpu, so they share one gate (section 11)
    preset: llama_cpp
    base_url: http://llm:8081/v1
    models:
      - name: nomic-embed-text
        capabilities: [embedding]
  - name: anthropic
    preset: anthropic
    api_key: ${ANTHROPIC_API_KEY}          # secrets stay in the secret store

routes:
  chat:              [anthropic/claude-sonnet-4-6]
  categorize:        [gpu/qwen3-8b, anthropic/claude-haiku-4-5]
  shadow_categorize: [anthropic/claude-haiku-4-5]
  embed:             [embed/nomic-embed-text]
  # chat may also list an agent endpoint; it serves only families whose chat mode is external:
  # chat:              [anthropic/claude-sonnet-4-6, assistant/main]
  # an entry can override json_mode or name its prompt file, for that entry only:
  # categorize:        [{ model: gpu/qwen3-3b, prompt: categorize_transactions_short }, gpu/qwen3-8b]
  # shadow_categorize: [{ model: gpu/qwen3-8b, json_mode: json_object }]
  # categorize:        [{ model: openai/gpt-5.4-nano, reasoning_effort: low }]
  # shadow_categorize: [{ model: gpu/qwen3-8b, prompt: categorize_transactions_trial }]

shadow_rates:
  categorize: 0.1                          # share of categorize runs (batches) that also run on shadow_categorize
```

- `Ai::ConfigFile.load!` runs at boot in processes that run the AI capsules. It skips the load
  when the file's digest matches `Setting.ai_config_digest`, and takes a Postgres advisory lock so
  two AI workers booting together don't race.
- The loader records the digest it loaded in `Setting.ai_config_digest` (7a). Each AI worker
  also records the digest it loaded in its Sidekiq process info (a label set at startup), and if two AI workers have
  different digests, the health page says "AI workers have different AI config" (section 13).
  Both of those are 8a's.
- Endpoints are upserted by `name`, so their ids survive a reload, and so do families' own
  keys and routes. An endpoint removed from the file is deleted, with every
  family key and family model on it.
- `bin/rails ai:export_config` never writes a key in clear. Each key becomes a placeholder named
  after its endpoint (`api_key: ${AI_KEY_ANTHROPIC}`), and a comment at the top lists the
  variables to set. `--with-secrets` also writes the endpoints' keys, set by a super admin, to
  the gitignored `.env.ai_config_secrets` (mode 600). Family keys are never exported, with or
  without it.
- Every example key, in `config/ai.example.yml`, the upgrade guide and the contributor guide,
  is a `${VAR}` placeholder, never a key-shaped string, so Pipelock's secret scan passes in CI.
  #4440's example ENV values failed that scan.
- `${VAR}` interpolates from the environment, so keys can come from Docker or Kubernetes secrets.
  Apart from the deprecated path in section 4.5, this is the only place AI secrets are read from
  ENV.
- A file that fails validation stops the boot, with an error naming the line. A half-loaded AI
  configuration is worse than none.

### 4.5 The old AI ENV and settings

Existing installs carry AI configuration in ENV (`OPENAI_ACCESS_TOKEN`, `OPENAI_URI_BASE`,
`OPENAI_MODEL`, `ANTHROPIC_API_KEY`, `JEV_*`, `EMBEDDING_*`, `EXTERNAL_ASSISTANT_*`,
`LLM_PROVIDER`, `VECTOR_STORE_PROVIDER` and the rest) and in `Setting` fields. They take two
paths.

**Installs configured in the UI** migrate with a data migration. The old `Setting` values become
endpoint, model and route rows. It runs inside the database, so no container is involved.
`Setting`'s AI fields take their defaults from ENV (`field :openai_access_token, default:
ENV["OPENAI_ACCESS_TOKEN"]`), so the accessor returns ENV values on an ENV-configured install. The
migration reads only stored rows (`Setting.where(var: ...)`), never the accessors, or it would save
ENV values as if they had been set in the UI.

**Installs configured in ENV** keep working for a deprecation period (call by @josh-sanders during development of PR #4440). The old AI ENV is read as a
generated config file. At boot, an AI worker that finds old AI ENV and no `AI_CONFIG` runs
`Ai::LegacyEnvConfig`:

1. It resolves each old value the way today's code does (ENV, then any value still in the old
   `Setting` fields), so behaviour doesn't change.
2. It builds the same structure as the config file:
   - **Endpoints and models.** `OPENAI_URI_BASE` makes a `compatible` endpoint with
     `responses_api` taken from `OPENAI_SUPPORTS_RESPONSES_ENDPOINT`; without it, the OpenAI
     preset. An endpoint made from `OPENAI_URI_BASE` is `local`, so an http URL that works today
     keeps working under the https-for-cloud rule (section 7). The external assistant becomes a
     `compatible` endpoint with `agent: true`, listed in the `chat` route after the built-in
     model. `JEV_CONCURRENCY` becomes the Jev endpoint's
     `parallel_requests`.
   - **Routes.** One route per feature, using the model today's resolution would pick
     (`LLM_PROVIDER`, then `llm_provider_order`). `embed` uses the embedding endpoint, or the
     OpenAI vector store where today's adapter would use it. On an instance with one family that
     chose Jev for categorization, `categorize` lists Jev first. A generation route lists only
     that model, never the other provider's, so failover (section 5.4) can't send a family's
     data to a provider today's resolution wouldn't use (call by @josh-sanders during
     development of PR #4440, in 2c's plan); `chat` keeps both until PR 6.
3. It loads that through `Ai::ConfigFile`, with the same digest check and the same all-or-nothing
   rule. The instance AI pages are read-only and say "Set by the old AI environment variables
   (deprecated)".
4. It logs a deprecation warning at every boot, naming the variables it found.

There's no import-done flag and no one-time race: every AI worker boot reads the same ENV, and a
matching digest skips the work.

**What counts as old AI ENV.** The source is `:legacy_env` when `AI_CONFIG` is unset and any of
these is set and non-empty: `OPENAI_ACCESS_TOKEN`, `OPENAI_URI_BASE`, `ANTHROPIC_API_KEY`,
`ANTHROPIC_ACCESS_TOKEN`, `ANTHROPIC_BASE_URL`, `JEV_API_KEY`, `JEV_ENDPOINT`,
`EMBEDDING_URI_BASE`, `EXTERNAL_ASSISTANT_URL`. They're the variables that name an endpoint or its
key. A tuning variable alone (`LLM_PROVIDER`, `OPENAI_MODEL`, a timeout) doesn't trigger it; when
the source is `:ui` or `:config_file`, the boot warning names the old tuning variables it found as
ignored. `LANGFUSE_*`, `QDRANT_*`, `AI_DEBUG_MODE`, `RAILS_AI_MAX_THREADS` and the MCP variables
aren't AI model configuration and are never read by this path.

**Where each old variable goes.** The same table drives `Ai::LegacyEnvConfig` and the UI data
migration (each variable's `Setting` field, where it has one, maps the same way):

| Old variable (`Setting` field) | Becomes |
|---|---|
| `OPENAI_ACCESS_TOKEN` (`openai_access_token`) | `api_key` of the OpenAI endpoint, or of the `compatible` endpoint when `OPENAI_URI_BASE` is set |
| `OPENAI_URI_BASE` (`openai_uri_base`) | A `compatible` endpoint named `openai_compatible`; `location: local` for http, `cloud` for https, as for `EMBEDDING_URI_BASE` |
| `OPENAI_MODEL` (`openai_model`) | A model on that endpoint, listed in every route the OpenAI side served. With `OPENAI_URI_BASE` set and no model, today's code builds no client and the settings page refuses to save (`Setting.validate_openai_config!`, help text from #4408), so the endpoint gets no model or routes, with a boot warning naming the missing variable |
| `OPENAI_SUPPORTS_RESPONSES_ENDPOINT` | `responses_api` on the endpoint |
| `OPENAI_SUPPORTS_PDF_PROCESSING` | `vision` on the model |
| `OPENAI_EXTRA_HEADERS` | `extra_headers` on the endpoint |
| `OPENAI_REQUEST_TIMEOUT` (`openai_request_timeout`) | `timeout_seconds` on the endpoint |
| `LLM_JSON_MODE` (`openai_json_mode`) | `json_mode` on the endpoint |
| `openai_reasoning_effort` (#3605's settings field), and `OPENAI_REASONING_EFFORT` only if #3605 merged before 2c | `reasoning_effort` on every route entry the OpenAI side serves. Until PR 7 this is how a self-hoster sets effort; 2c has no other source |
| `ANTHROPIC_API_KEY`, `ANTHROPIC_ACCESS_TOKEN` (`anthropic_access_token`) | `api_key` of the Anthropic endpoint |
| `ANTHROPIC_BASE_URL` (`anthropic_base_url`) | `base_url` of the Anthropic endpoint |
| `ANTHROPIC_MODEL` (`anthropic_model`) | A model on the Anthropic endpoint |
| `ANTHROPIC_REQUEST_TIMEOUT` | `timeout_seconds` on the Anthropic endpoint |
| `ANTHROPIC_MAX_TOKENS` | `max_output_tokens` on the Anthropic model |
| `LLM_PROVIDER` (`llm_provider`) | Which endpoint's model a generation route lists (only that one), and which comes first in `chat` (`llm_provider_order`) |
| `LLM_CONTEXT_WINDOW` (`llm_context_window`) | `context_window` on each LLM model |
| `LLM_MAX_RESPONSE_TOKENS` (`llm_max_response_tokens`) | `max_output_tokens` on each LLM model |
| `LLM_MAX_ITEMS_PER_CALL` (`llm_max_items_per_call`) | `batch_size` on each LLM model |
| `LLM_MAX_HISTORY_TOKENS`, `LLM_SYSTEM_PROMPT_RESERVE` | Dropped: the chat history budget comes from the model's window (section 8.4) |
| `JEV_API_KEY`, `JEV_ENDPOINT`, `JEV_MODEL` (`jev_*`) | The Jev endpoint (`jev` preset, or `jev_local` for an http URL) and its model. The URL loses its `/v1/systemone` path; an OpenRouter URL becomes RubyLLM's `openrouter` provider (from PR 5); an endpoint at any other path is left out, with a boot warning naming it, so `categorize` uses its next route |
| `JEV_REQUEST_TIMEOUT`, `JEV_CONCURRENCY` | `timeout_seconds` and `parallel_requests` on the Jev endpoint |
| `CATEGORIZATION_PROVIDER` (`Setting.categorization_provider`, from 2d) | The instance's Jev choice until the deprecated ENV path goes: `categorize` lists Jev and `shadow_categorize` the LLM, or the other way round. 2d's migration copies a single-family instance's `families.categorization_provider` into the setting (call by @josh-sanders during development of PR #4440, in 2d's plan) |
| `CATEGORIZATION_CONFIDENCE_THRESHOLD` | Dropped: it overrode a family setting, which ENV no longer does. Upgrade note: set it on the categorization page |
| `CATEGORIZATION_SHADOW_RATE` | Dropped in 7a: the family's rate applies until PR 7 moves it to `Setting.ai_shadow_rates["categorize"]` (call by @josh-sanders 2026-12-08) |
| `EMBEDDING_URI_BASE`, `EMBEDDING_ACCESS_TOKEN` | A `compatible` endpoint named `embed` and its key; `location: local` for http, `cloud` for https. No `extra_headers`: embedding requests send none, as today, even when the endpoint falls back to the OpenAI URL whose requests carry `OPENAI_EXTRA_HEADERS`. A gateway that needs a header on every request rejects them until PR 7 |
| `EMBEDDING_MODEL`, `EMBEDDING_DIMENSIONS` | A model on `embed` with `capabilities: [embedding]` and `embedding_dimensions` |
| `VECTOR_STORE_PROVIDER` | `openai`: the `embed` route uses the OpenAI endpoint's vector store. `pgvector` or `qdrant`: `Setting.vector_store_backend` |
| `EXTERNAL_ASSISTANT_URL`, `_TOKEN`, `_MODEL` (`external_assistant_*`) | A `compatible` endpoint with `agent: true`, its key and model, listed in the `chat` route |
| `EXTERNAL_ASSISTANT_AGENT_ID`, `_SESSION_KEY`, `_ALLOWED_EMAILS` | `agent_settings` on that endpoint |
| `ASSISTANT_TYPE` | Dropped: chat mode is a family setting (section 6) |
| `ASSISTANT_MAX_TOOL_CALL_ITERATIONS` | `Setting.ai_max_tool_rounds` |
| The external assistant's 120 s read timeout (`Assistant::External::Client::TIMEOUT_READ`, hard-coded) | `timeout_seconds` on the agent endpoint |
| `AI_RESPONSE_TIMEOUT` (`ai_response_timeout`) | `Setting.ai_response_timeout` |
| `AI_HEALTH_PROBE_TIMEOUT` (`ai_health_probe_timeout`) | Dropped: probes use the endpoint's timeout |
| `AI_HEALTH_PROBE_CACHE_TTL` | Dropped: today's default becomes a constant in `AiHealth::Probe` |

**Leaving the old ENV.** The warning also appears as a banner for the super admin on the AI
settings pages. Both name the command `bin/rails ai:export_config > ai.yml`, which writes the
equivalent config file. The operator then either mounts it as `AI_CONFIG`, or removes the
variables and manages AI in the UI. The upgrade guide names the release that stops reading the
old variables; that release deletes `Ai::LegacyEnvConfig` and the old `Setting` fields.

### 4.6 Instance values on `Setting`

Four instance-wide values stay on `Setting`, without ENV:

```ruby
field :vector_store_backend,    type: :string,  default: "pgvector",
                                validates: { inclusion: { in: %w[pgvector qdrant] } }
field :ai_max_tool_rounds,      type: :integer, default: 8    # was ASSISTANT_MAX_TOOL_CALL_ITERATIONS
field :ai_response_timeout,     type: :integer, default: 90   # exists today; AI_RESPONSE_TIMEOUT no longer overrides it
field :ai_shadow_rates,         type: :hash,    default: {}   # feature key => 0..1, e.g. { "categorize" => 0.1 }
```

**The external assistant's timeout is a setting, and a turn isn't sent twice** (added 2026-11-25).
Today its read timeout is hard-coded at 120 seconds, and after it Sure sends the whole turn again, up
to three times in all. Measured with OpenClaw on a local model, where turns took up to 455 s: the
agent starts over each time, and tools it already called in Sure, writes included, can run again. The
timeout becomes the agent endpoint's `timeout_seconds` (section 4.5), and a request the agent may
have begun is never sent again: only one that never connected is.

`ai_max_tool_rounds` and `ai_response_timeout` bound a chat turn (section 5.5). The deprecated ENV path maps
`ASSISTANT_MAX_TOOL_CALL_ITERATIONS` and `AI_RESPONSE_TIMEOUT` onto them.
`ai_health_probe_timeout` and `AI_HEALTH_PROBE_TIMEOUT` go: probes use each endpoint's
`timeout_seconds` (section 13). `ai_shadow_rates` replaces the family's
`categorization_shadow_rate` in PR 7, with each family's opt-in: an instance with one family
copies its rate, any other starts at 0 with an upgrade note (section 8.2). The config file sets it as `shadow_rates:`.

They're set on the instance-wide AI pages, or in the config file, under the same all-or-nothing
rule. Changing any of them requires `User#manages_instance_settings?`, which is true for super
admins and for the admin of the only family on a self-hosted install.

`Ai::Config.current` returns a frozen snapshot of the three tables and these values, plus
`source` (`:ui`, `:config_file` or `:legacy_env`), which the loader stores. Each process caches it
and checks a version stamp in `Rails.cache` (`ai/config/version`) at the start of every job, which
costs one cache read. The stamp is bumped by an `after_commit` on `AiEndpoint`, `AiModel`,
and `AiRoute` (not `AiEndpointCredential`: family keys are read per call, outside the snapshot;
7c), by a write to any of the four AI `Setting` fields, and by
the config loader after it loads. The web reads `source` to decide whether the instance-wide
pages are read-only; it never looks for the file or the ENV itself.

### 4.7 No new AI ENV

ENV variables are permanent once released, they differ between containers, and coding agents add
them by default because it's the shortest path. The cop `Sure/NoAiEnv` flags any `ENV[...]` or
`ENV.fetch` read of an AI-looking name (`OPENAI_*`, `ANTHROPIC_*`, `LLM_*`, `JEV_*`,
`EMBEDDING_*`, `AI_*`, `CATEGORIZATION_*`, `ASSISTANT_*`, `EXTERNAL_ASSISTANT_*`,
`VECTOR_STORE_*`) outside `app/models/ai/config_file.rb` and `app/models/ai/legacy_env_config.rb`.
The second entry goes when the deprecated variables stop being read. Its message points to the
right place:

> AI configuration lives in the `ai_*` tables and the AI config file, not in ENV. Add a column,
> a preset field or a config file key instead. See `docs/llm-guides/ai-pipeline.md`.

`LANGFUSE_*`, `AI_DEBUG_MODE` (an operator's logging switch) and the proxy variables aren't AI
configuration and aren't flagged.

## 5. Routing

### 5.1 The routing table (code)

Code defines each feature: its lane, what its models need, its consent level and the data it
sends. Changing any of these changes what data leaves the box, so it goes through review and the
architecture tests and can't be changed at runtime.

```ruby
# app/models/ai/routes.rb — THE routing table.
module Ai::Routes
  MATRIX = {
    chat:              { lane: :interactive, needs: %i[tools streaming],        consent: :user,
                         sends: %i[chat_messages looked_up_financial_data stored_document_text] },
    bill_setup:        { lane: :interactive, needs: %i[structured_output],      consent: :user,
                         sends: %i[transaction_dates transaction_amounts transaction_names category_names bill_configuration] },
    extract_pdf:       { lane: :prompt,      needs: %i[structured_output],      consent: :user,   # vision, documents, ocr: per way of reading (8.1)
                         sends: %i[uploaded_document] },
    embed:             { lane: :prompt,      needs: %i[embedding],              consent: :user,
                         sends: :depends_on_vector_store },
    search_documents:  { lane: :interactive, route_of: :embed, consent_as: :embed, consent: :user,
                         sends: %i[search_query] },
    categorize:        { lane: :background,  needs: { generation: %i[structured_output], judgement: %i[judge] }, consent: :family,
                         sends: %i[transaction_names transaction_amounts provider_category_hints category_names] },
    shadow_categorize: { lane: :background,  shadow_of: :categorize,            consent: :family },
    detect_merchants:  { lane: :background,  needs: %i[structured_output],      consent: :family,
                         sends: %i[transaction_names merchant_names] },
    enhance_merchants: { lane: :background,  needs: %i[structured_output], consent_as: :detect_merchants, consent: :family,
                         sends: %i[merchant_names] }
  }.freeze

  QUEUES = { interactive: "ai_interactive", prompt: "ai_prompt", background: "ai_background" }.freeze

  def self.fetch(feature)     = MATRIX.fetch(feature)
  def self.queue_for(feature) = QUEUES.fetch(fetch(feature)[:lane])
  def self.needs_for(feature) = fetch(source_of(feature)).fetch(:needs)                    # follows shadow_of and route_of
  def self.source_of(feature)   = fetch(feature).values_at(:shadow_of, :route_of).compact.first || feature
  def self.consent_key(feature) = fetch(feature)[:consent_as] || feature                   # a shadow has its own consent (section 8.2)
  # Everything sent under one consent key: a row on the AI features page covers its whole group.
  def self.sends_for(key) = MATRIX.select { |f, _| consent_key(f) == key }.flat_map { |_, spec| Array(spec[:sends] || spec[:shadow_of]&.then { fetch(_1)[:sends] }) }.uniq
end
```

- `extract_pdf` covers two generations, `ReadPdf` and `ExtractBankStatement`. They send the same
  data under the same consent.
- **One consent row per thing a person recognises.** `consent_as:` puts a feature under another's
  consent: `search_documents` under `embed` ("Documents") and `enhance_merchants` under
  `detect_merchants` ("Merchants"). The AI features page shows six rows, in this
  order: Chat, Categories (`categorize`, with a switch for its shadow runs), Merchants, Bills
  (`bill_setup`), PDF import (`extract_pdf`) and Documents. These names and this order are used on
  every AI page: the routes pages, the family routes page and the consent rows (call by
  @josh-sanders, 2026-12-12). Each row's manifest is everything its group sends (`sends_for`). Feature
  keys, routes, lanes and usage stay per feature.
- "Dig in with AI" and the bills AI review are chats, so they use `chat`.
- `shadow_categorize` inherits `needs` and `sends` from `categorize`, but not its consent: a family
  opts in to shadow runs separately (section 8.2).
- `search_documents` (the `search_family_files` tool, from chat or MCP) has no model list of its
  own: it uses `embed`'s route and needs, because a query vector must come from the same model as
  the stored ones, or the same vector store. Its lane is interactive, because someone is waiting.
  It returns only documents the asking user may read: #3422 links each document to its account
  (`FamilyDocument.readable_by`), and that filter stays.
- `stored_document_text` is chat's tool `get_document_text` (#3422), which reads a vault
  statement's text into the conversation and makes no AI call of its own. It's in chat's manifest
  from PR 2, so PR 7's consent migration counts it as agreed for families with chat on, whichever
  of #3422 and 2b lands first.
- `Ai::Routes.needs_for(feature)` follows `shadow_of` and `route_of`, so the router checks
  capabilities against the feature the needs come from.
- A hash of needs (`categorize`) means the feature has a generation and a judgement: a route
  qualifies if its model meets either set, and the plumbing picks the class per route
  (section 8.1).
- There's one chat feature. Every chat entry point (the chat page, the API, "Dig in with AI", the
  bills AI review, #3442) asks for `chat`. The `chat` route can list model routes and agent
  endpoints, and the family's chat mode picks which kind serves it (section 5.3). An agent
  endpoint never serves any other feature, so an external assistant never receives background
  work.
- The kind of call (generation, judgement, conversation, embedding) comes from the class that
  declares the feature, not from a field.
- `embed`'s manifest depends on the route: whole files go to an OpenAI vector store, or chunks to
  an embedding model.

**Feature keys.** A key appears in config files, `llm_usages.operation`, `families.ai_consents`,
Langfuse trace names and i18n keys, so it's chosen once:

- It's the shortest name an admin would recognise on the usage page, which sums usage per
  feature. (The AI features page shows six row labels instead, section 6.)
- It's snake_case and never names a provider or a model.
- A shadow route is `shadow_<feature>`.
- Once released, it's permanent. Renaming one needs a migration and an upgrade note.

Class names stay descriptive and declare their key: `CategorizeTransactions` declares
`feature :categorize`.

### 5.2 Routes (configuration)

Configuration gives each feature **one ordered list of models**:

```
chat              → anthropic/claude-sonnet-4-6
categorize        → gpu/qwen3-8b, anthropic/claude-haiku-4-5
shadow_categorize → jev/jev-latest
embed             → embed/nomic-embed-text
```

The first model is the normal choice. A later one is used only when an earlier one is down
(failover) or the earlier model can't handle the request (escalation). A busy local host
isn't a reason to move on: the call waits, interrupts background work or re-enqueues (section 11), so work never
leaves for the cloud just because the local model is busy. One list covers all three, so there's
no separate duty, standby, failover or escalation setting. A feature with no list is
`:not_configured`.

Two local servers are two endpoints in the same list. A family that blocks the cloud endpoint
(section 6) never reaches the second entry.

### 5.3 The router

One function answers "for this feature, for this family and user, what may run, and why not?".

```ruby
# app/models/ai/router.rb
class Ai::Router
  def initialize(family:, user: nil) = (@family, @user = family, user)

  # @return [Ai::Plan, Ai::Availability(unavailable)]
  def resolve(feature)
    spec   = Ai::Routes.fetch(feature)
    listed = @family.ai_routes_for(spec[:route_of] || feature)   # the family's route if customised, else the super admin's; each entry with its key (7c)
                                .select { |route| route.agent? == agent_chat?(feature) && route.serves_user?(@user) }   # agent allowed emails
    return Ai::Availability.unavailable(:not_configured) if listed.empty?   # first: nothing to consent to

    if (reason = Ai::Consent.denial(feature, spec, family: @family, user: @user))
      return Ai::Availability.unavailable(reason)
    end

    capable = listed.select { |route| route.agent? || route.model_capable?(Ai::Routes.needs_for(feature)) }
    spend   = Ai::Spend.for(family: @family, endpoints: capable.map(&:endpoint))
    priced  = capable.reject { |route| route.paid? && spend.limit_reached_for(route) }   # free ($0) entries always stay
    capped  = priced.size < capable.size

    return Ai::Availability.unavailable(:capability_missing) if capable.empty?
    return Ai::Availability.unavailable(:cost_cap_reached, detail: spend.reached_limit) if priced.empty? && capped

    Ai::Plan.new(feature:, lane: spec[:lane], routes: priced)
  end

  private
    # An agent endpoint serves chat for families whose chat mode is external, and nothing else.
    def agent_chat?(feature) = feature == :chat && @family.chat_mode_external?
end
```

- **Chat mode chooses the routes, not the feature.** A family in external mode gets only the
  agent endpoints in `chat`'s list; a family in built-in mode gets only the model routes. Every
  chat entry point asks for `chat` either way. An external family with no agent endpoint in the
  list resolves to `:not_configured`.
- `Ai.available?(feature, family:, user:)` and `Ai.availability(...)` wrap `resolve` and replace
  every check in the table in section 1. `User#ai_available?` becomes a one-line delegate, kept
  for the API and the mobile auth payload.
- `preferred_llm_provider`, `llm_provider_order`, `Family#resolved_categorization_provider`,
  `#shadow_categorization_provider`, `#categorization_model_name`, `Chat.default_model` and
  `Assistant::Provided#get_model_provider` are deleted with their 87 test stubs: the non-chat
  ones in PR 2, the chat ones in PR 6.
- The code above is the final shape. The family consent checks arrive in PR 7, and the
  `priced` line in 7b (the endpoint limit) and 7c (the family limits).
- The router doesn't look at liveness. Down endpoints and busy hosts are the sequencer's concern
  at run time (section 11), so availability doesn't flicker when a worker restarts.

### 5.4 Failover, escalation and what the user sees

- **No overflow.** The sequencer takes the first route in the plan that isn't marked down. If its
  local host is busy, the call waits, interrupts or re-enqueues (section 11); it doesn't move to the next
  entry.
- **Failover: something is down.** On `Ai::Error::Timeout`, `Upstream`, `RateLimited`,
  `Unreachable`, `Unauthorized`, `NoCredit` or `ModelMissing`, the failure is marked down (below)
  and the generation moves to the next route in the list that isn't marked down, on any server:
  the next model on the same gateway, or another endpoint.
- **Escalation: this model can't handle this request.** On `Ai::Error::InvalidOutput` or
  `ContextTooLong`, the generation moves to the next route, which may be a bigger model on
  the **same** endpoint (a 3B and a 20B on one llama.cpp host). Nothing is marked down: the
  endpoint is fine, and other requests may suit the small model. `InvalidOutput` is raised only
  after the transport's own JSON-mode fallbacks and tolerant parsing have failed, so the small
  model really couldn't do it. A batch that's too big for the model is split first, on the same
  route (section 8.1, "Batches"); only a single item that still doesn't fit escalates.
- **No retry on other `Refused` errors.** A malformed request is our bug, and every model would
  refuse it.
- **Limits.** The list is the limit: a call moves down it until a route answers or none is left,
  and then the last error stands. Each attempt's time budget (section 7), and for chat the turn
  deadline and failover only before the first chunk (section 5.5), bound the wait. Both only use
  routes in the family's route (section 4.2), and every failed attempt's usage is still recorded.
- **One failover layer.** Sure's list is the only one: RubyLLM's `with_fallbacks` isn't used
  (section 8.4). Several models on one gateway are several entries, each with its own settings,
  and every model that may see the family's data is one the admin listed.
- **Down marks: the smallest thing the error proves broken.** The router marks it down for
  60 seconds, so the next call skips it without waiting for the same timeout. The marks are in
  `Rails.cache`; 8a moves them to `Ai::SharedState`, so the web sees a worker's marks on every
  install. A fresh failed reachability probe marks it down too (8a), except a model the server's
  list leaves out, since some gateways don't list every model they serve. This is a call by @josh-sanders during development of PR #4440,
  from the spike's "Failover on a gateway"; other behaviour is for an issue.
  - **The server**, keyed by normalised base URL (host and port: a chat server can be down while
    the embedding server on the same host is up), so every endpoint row on it is skipped: when no
    response came back (`Unreachable`, which includes a connect timeout), and on a `Timeout` or
    `Upstream` from a `local` endpoint, one process that fails as a whole.
  - **The key** on `Unauthorized` or `NoCredit`: the endpoint row with its own key, or the
    endpoint row and family when a family brought its own (section 4.2), so one family's key
    problem never blocks another family or the instance key.
  - **The model on that key** otherwise: a cloud endpoint's `Upstream`, `Timeout` or
    `RateLimited`, and `ModelMissing`. A gateway (OpenRouter, Vercel AI Gateway, Bedrock) is one
    endpoint in front of many models, and its 503 or 429 usually belongs to one upstream model,
    so the rest of the gateway stays in use. A 429 on the whole key costs one call per listed
    model on it before the list moves on.
- **When every route is marked down, who is waiting decides.** A mark is keyed by server, key or
  model, not by family, so on a feature with one route a single failure would otherwise refuse
  every family's clicks for 60 seconds without a request (found by luis-ibanez testing the stack).
  Call by @josh-sanders, 2026-11-24, for any mark, a wrong key or a spent balance included:
  - **Someone is waiting** (the interactive lane: a click on the web thread, or a job on
    `ai_interactive`): the routes are tried anyway, in order.
  - **A job** (the prompt and background lanes) fails at once and sends nothing. When the marks
    are for failures that pass on their own, that is `Ai::Error::MarkedDown`, and
    `Ai::GenerationJob` waits out the mark (60 seconds plus 1–10) up to ten times, without spending
    its five tries. Then it gives up through its requester.
  - Every lane still writes marks, and a marked route is still skipped while another is up.

  Built in #5769 as an option on the call; 4a (#5756) takes it from the lane.
- **What the user sees** (chat in 6a, the dialogs in 8a). Each chat answer shows
  the model and endpoint that wrote it (`claude-sonnet-4-6 · Anthropic`), and the one it switched
  from, if any (`claude-sonnet-4-6 · Anthropic (switched from qwen3-8b · gpu)`). It sits under the
  answer, not below the message input, because the model can change within a chat. The assistant
  message stores the route that served it. The two bill suggestion dialogs show the same line, after a
  failover or an unusable answer. Background failovers
  and escalations write a `DebugLogEntry`.
- **The "AI unavailable" notice.** When a feature the family has consented to resolves to
  unavailable, or every route in its plan is down, the family admin sees it as that row's status
  on the AI features page and in a dismissible banner that links to the row: "Categorization is
  unavailable: none of its models can be reached." Nothing is stored: the status is worked out on
  each page load from `Ai.availability` and the down marks. Dismissing the banner hides it for
  that user until they next sign in (a session value); the row still shows it.
  The banner is only for a feature that stopped working: every route down, a spending limit
  reached, or consent outdated. One with no model, or no capable model, says so on its row and the
  health page only, or a family that turned everything on would be told at every sign-in about a
  feature nobody set up (call by @josh-sanders, 2026-12-16).

### 5.5 Chat continuation and the vector store

- **Chat on a `responses_api` endpoint** sends the history rebuilt from `messages`, through
  RubyLLM's stateless Responses protocol (`store: false`, encrypted reasoning replayed each round);
  `previous_response_id` and `chats.latest_assistant_response_id` go in PR 6. The endpoint's
  `responses_api` flag stays the seam, set as RubyLLM's `<slug>_protocol` in the endpoint's context
  (the OpenAI provider otherwise uses Responses even on a local base): if crmne/ruby_llm#1724 lands, chaining is one provider
  option per endpoint (call by @josh-sanders, 2026-12-03; see [`pr-6-chat.md`](pr-6-chat.md)). Failover happens only at the start of a turn, never
  in the middle of a stream. That's a product choice, not a limit: the spike moved a turn from
  gpt-oss to Gemini after a tool call, using Google's placeholder signature, and RubyLLM's own
  fallbacks switch models even after chunks have streamed. What it avoids is an answer half
  written by one model and finished by another.
- **Provider state follows its producer.** Each assistant message stores the route, endpoint and
  model that produced it. Its provider state (reasoning text, `reasoning_details`, thinking
  signatures) rides RubyLLM 2.2's own columns: `messages.thinking_text` / `thinking_signature`
  at the message level, and `thought_signature` on the tool call — Sure keeps no `provider_state`
  column of its own. Today only Gemini's tool-call signatures have a home, in `tool_calls.extra_content`
  (they move into `ruby_llm_tool_calls` with PR 6). `Ai::Conversation::History` sends that
  state only to the same endpoint and model, and drops it otherwise. On the persisted chat
  RubyLLM does most of this itself: each message carries its `ruby_llm_usages` rows, so
  `Protocol::NativeContent` strips reasoning, raw content and thought signatures whenever the
  provider or the model differs. It compares the provider slug and model id, not the endpoint,
  so Sure's rule still covers one case: two endpoints under the same slug serving the same model
  id (a local llama.cpp and a cloud compatible host both running gpt-oss). Without the rule, a
  local model's reasoning, which can quote the family's data, goes to a cloud provider on the
  next turn (spike: "Switching providers partway through a chat"). Where the rule plugs in is
  open: see "Open for PR 6's spike" in section 8.4.
- **Gemini and other models' tool calls.** Gemini refuses a tool round another model started
  (400, missing `thought_signature`). Sure doesn't add Google's placeholder signature
  (`skip_thought_signature_validator`): failover happens only before a turn's first chunk, so
  Gemini never continues another model's round, and it checks only the current turn. The one
  case left, a Retry of a failed turn whose tools ran on another model, gets an error; PR 7's
  Gemini preset can use RubyLLM's native Gemini protocol, which sends the placeholder itself
  (call by @josh-sanders, 2026-12-03).
- **Bounded turns.** Sure drives the turn and RubyLLM runs the tools, a product decision with the
  spike's evidence on both sides (section 8.4). The driver bounds the turn twice: at most `Setting.ai_max_tool_rounds` rounds, with the last
  round sent without tools so the model must answer, and at most `Setting.ai_response_timeout`
  seconds for the whole turn, after which the turn stops and the message says so. Today's
  responder already caps rounds; the cap moves into the plumbing so every transport and the
  RubyLLM adapter get it. When chat runs on an agent endpoint, Sure can't see the agent's own
  loop, so only the turn timeout applies.
- **The `embed` route picks the vector adapter** (call by @josh-sanders during development of PR #4440, keeping the pluggable store #961,
  #1211 and #1986 built). If its endpoint has `vector_store`, documents go
  to an OpenAI-style vector store, and the manifest says whole files are sent. Otherwise chunks go
  to the route's embedding model and are stored in `Setting.vector_store_backend` (pgvector or
  Qdrant). `VECTOR_STORE_PROVIDER` is read through the deprecated ENV path (section 4.5), which
  keeps today's defaults, pgvector on Anthropic installs included (#1986).
- **The OpenAI vector store adapter, fixed** (spike, live on the two sample statements):
  - it waits for indexing and records the outcome as the document's status: indexing is
    asynchronous, and today a document is `ready` before it can be found;
  - it records an empty index (`usage_bytes: 0`, a scan with no text layer) as unreadable rather
    than ready;
  - removing a document, or the family, deletes the file from OpenAI's Files API. Today
    `remove_file` only detaches it and `delete_store` leaves the files, so every uploaded
    statement stays on OpenAI. That's a bug on `main` now;
  - it uploads under the document's own filename, not a `Tempfile`'s, which search results
    otherwise show the model;
  - `search_documents` drops results below a score threshold: every search returned the one
    indexed statement, relevant or not. 2e ships 0.3 for both stores, calibrated on OpenAI's
    store; live, pgvector's unrelated matches scored 0.47 (`gemini-embedding-001`) and 0.77
    (granite), so from PR 7 the threshold is a setting per embedding model, for both stores, with
    0.3 as the default (call by @josh-sanders during development of PR #4440);
  - its client is built by `Ai::Transport::Http`, so it gets the proxy, TLS settings and headers.
- **Statements in the vault are indexed too (#3422, open).**
  #3422 queues `IndexAccountStatementJob` after every statement upload (the web vault, MCP's
  `upload_account_statement` and `/imports`), so `search_family_files` finds them. #3422 lands
  after 2d (#4765) and before 2e, whose PR is stacked on both and moves #3422's pieces onto
  the plumbing (call by @josh-sanders during development of PR #4440). The recommendation posted
  on #3422, which it took, was three changes: the job runs on `ai_low_priority`, inside #4237's AI capsule; it's queued only
  when `VectorStore.configured?` and the uploading user has `ai_enabled?`, because a vault upload
  isn't an AI action and on an OpenAI vector store it sends the whole statement to OpenAI; and it
  reads PDFs through `Pdf::TextExtractor` (#4054).
  - **The job is an `embed` call.** It runs on `embed`'s lane, and is queued only when
    `Ai.available?(:embed, family:, user:)` is true for the uploader and the uploader's
    `ai_enabled` switch is on. 2e replaces #3422's `VectorStore.configured?` with
    `Ai.available?(:embed)` and keeps the switch as its own check, because `Ai::Consent` checks
    the switch only for chat and bills until PR 7. `/imports` keeps
    indexing without the switch, as today: there the user asked for AI.
  - **Indexing catches up** (call by @josh-sanders during development of PR #4440). From PR 7,
    when a family admin turns Documents on, or an `embed` route appears for a family that has it
    on, one `embed` job indexes every stored statement that isn't indexed yet. #3422's
    idempotency key (`account_statement_id`) and statement row lock keep it from indexing one
    twice, also against `ProcessPdfJob`.
  - **Deleting a statement deletes its copy.** #3422 removes it through `Family#remove_document`,
    which on an OpenAI store leaves the file in OpenAI's Files API until this section's fix lands
    in 2e. Files that earlier removals left there can't be traced to a row; 2e's release note
    says so and how to find them (call by @josh-sanders during development of PR #4440).
  - **Turning Documents off deletes nothing** (call by @josh-sanders, 2026-12-16, 7d): it stops
    indexing and search, and the copies stay until a family admin confirms deleting them on 7e's
    screen. **The Documents row alone decides indexing**: catching up indexes every stored
    statement, and an upload no longer checks its uploader's switch (same call).
- **A changed `embed` route never moves or deletes documents silently** (call by @josh-sanders
  during development of PR #4440, committed on #4791). When a family's `embed` route moves to
  another endpoint or model (PR 7), or between the instance's key and the family's own key
  (7c), the copies already indexed stay in the old store. Sure doesn't copy them into the new
  store, which may belong to another provider account, and doesn't delete the old store. Either
  happens only when a family admin confirms it on the AI features page, which names where the
  documents would go. **Decided 2026-12-16 (7e, call by @josh-sanders):** search reads only the
  copies indexed with the current model and key, and the Documents row lists older copies, not
  searched, with "Re-index here" and "Delete older copies". pgvector keeps one chunks table per
  vector size, so a model of another size never meets the old chunks.
- **Transaction attachments (#1204, #4999), if they go ahead** (recommended on #4791): an opt-in
  switch next to Documents on the AI features page, off by default, PDF and `.txt` only, as the
  maintainers agreed on #1204. PR 7's catch-up indexing then covers stored attachments as well as
  statements. Indexing hooks on the model or the attachment commit, not a controller, so
  attachments added when a transaction is created (#1346) are covered too, and keys on the blob,
  not the transaction, because `Transaction#carry_over_user_additions` moves attachments from a
  pending transaction to the posted one with `update_all`, which skips callbacks.

### 5.6 The external assistant

The external assistant is an agent, not a model. It has its own model, memory and tools, and it
calls Sure back over the MCP server. It's a `compatible` endpoint with `agent: true`, listed in
the `chat` route, and it serves only families whose chat mode is external (section 5.3). It never does background work: background features need Sure's
prompts, structured output and usage records, which an agent doesn't promise. An operator who
wants every call to go through their own stack points a plain `compatible` endpoint at it for
background work and keeps the agent for chat.

The agent mode sends OpenClaw's own routing headers, `x-openclaw-agent-id` and
`x-openclaw-session-key`, and keys the session per chat. Today's `X-Agent-Id` and
`X-Session-Key` are ignored by OpenClaw, so every chat in a family shares one agent session, a
bug on `main` now (spike: "The external assistant").

## 6. Consent and family settings

The household's financial data belongs to the family, so the family decides what may leave the
box. Each person then decides whether they use AI themselves.

**One concern.** Every family AI setting below, and the methods that read them
(`chat_mode_external?`, `ai_consented?`, `ai_endpoint_allowed?`, the family's
keys), lives in `Family::AiSettings`, a concern in `app/models/family/ai_settings.rb`.
`family.rb` has about 20 open PRs at any time, so it gains only one `include`.
`Family::AiPromptable` stays as it is.

**Delivery.** PR 2b ships `Ai::Consent` with the user switch, plus the
threshold and prompt overrides; PR 6 adds chat mode. PR 7 creates the AI features page with chat
mode and per-feature consent (`families.ai_consents`, the consent migration, member emails,
`:no_family_consent`, `:consent_outdated`), which fixes drift bug 4. Its own keys, models, routes
and spending come earlier, in 7c, on their own pages that the AI features page then links to. The
member switch is a section of that page, in 7d. Until each
lands, the router has no line for it: before PR 7 background features run without family
consent, as today. One rule is carried over rather than stubbed: today `mcp_only` turns chat
off (through `User#ai_available?`), so PR 6, which deletes that check, keeps the rule as one line
in `Ai::Consent` (`:no_family_consent` for `chat` when `assistant_type` is `mcp_only`). PR 7
deletes the line when the consent migration turns those families' Chat row off.

**The user switch before PR 7** (call by @josh-sanders during development of PR #4440). `users.ai_enabled` defaults to off, and only chat's
consent prompt turns it on, so PR 2b keeps today's checks instead of the final rule: chat and
bills need the switch; PDF import, document embedding and document search don't. Nothing is added
to the prompt. **7d keeps 2b's rule** (call by @josh-sanders, 2026-12-16): chat, bills and
document search need the switch, PDF import doesn't (the upload is the ask), and indexing follows
the Documents row only. The consent migration uses who clicked "Enable AI Chats" (`ai_enabled`
on) and doesn't change anyone's switch.

**Two family AI pages.** The AI features page holds everything about what AI the family uses: six
rows (Chat, Categories, Merchants, Bills, PDF import, Documents), each with its switch, manifest
and status ("On", "Off", "Unavailable: no model can read PDFs", with the fix beside it); chat mode
as the Chat row's selector; the endpoints section; and the members section. The categorization
page is about the categorization workflow (the confidence threshold), so it stays separate.
Prompts sit behind an "Advanced" link at the bottom of the AI features page; usage keeps its own
page. There's no separate overview page: the rows' status is the overview.

**Only controls that do something.** A control appears only where it changes something:

| Control | Shown when |
|---|---|
| Chat mode | The `chat` route lists an agent endpoint |
| Endpoint checkboxes | The instance has more than one endpoint (the list, with local and cloud labels, always shows) |
| Own-key field | The admin doesn't manage the instance, or the endpoint has no key of its own |
| Members section | The family has more than one member |
| Shadow comparison switch, under a row | The row's feature declares a shadow and its `shadow_` route lists a model |
| Confidence threshold (categorization page) | A model with `calibrated_confidence` is in the `categorize` route; otherwise the page says every answer is applied as it comes |
The `sends:` manifest is in the routing table from PR 2, so the generated docs table shows what
each feature sends before the AI features page exists.

```ruby
module Ai::Consent
  # @return [Symbol, nil] the reason the feature is denied, or nil when it's allowed
  def self.denial(feature, spec, family:, user:)
    consent_key = Ai::Routes.consent_key(feature)
    return :no_family_consent unless family.ai_consented?(consent_key)
    return :consent_outdated  unless family.ai_consent_covers?(consent_key, Ai::Routes.sends_for(consent_key))
    return :blocked_by_admin  if spec[:consent] == :user && user && !user.ai_allowed?
    return :user_disabled     if spec[:consent] == :user && !user&.ai_enabled?
    nil
  end
end
```

**Family settings**, all set by a family admin, never by ENV or the config file:

| Setting | Column | Default |
|---|---|---|
| Each row on or off (a consent key: six rows), on the AI features page with its data manifest and where the data may go (PR 7) | `families.ai_consents` (jsonb) | See the migration below |
| Chat mode: built-in or external | `families.assistant_type`, kept, with a check constraint on `builtin`, `external` (7d; a `chat_mode` rename dropped as churn, call by @josh-sanders, 2026-12-16) | `mcp_only` → `builtin` with chat switched off |
| The family's own key per cloud endpoint (7c) | `ai_endpoint_credentials` (section 4.2) | None: the endpoint's own key is used |
| The family's own models (7c) | `ai_family_models`: on the family's credential; name, capabilities, prices (null: no price) | None |
| The family's routes (7c) | `ai_family_routes` (feature, off) and `ai_family_route_entries` (an operator model or a family model, in order) | None: every feature uses the super admin's route |
| The family's own spending limit (7c) | `families.ai_own_cost_cap` | None |
| The operator's limit for the family (7c, set by a super admin) | `families.ai_operator_cost_cap` | None |
| Members allowed to use AI (7d) | `users.ai_allowed` (boolean, set only by a family admin) | `true` for every member, guests included |
| Categorization confidence threshold | `families.categorization_confidence_threshold` | 0.7, today's schema default. The code comment that says 0 is fixed. |
| Prompt overrides, one per feature | `families.ai_prompt_overrides` | Migrated (section 8.3) |

- **One place for AI features.** The AI features page is where a family admin turns each AI
  feature on or off. A maintainer asked for this in discussion #203: "one single place in
  `settings/` ... to turn different things on/off", rather than more flags and ENV. Turning a
  feature on is the family's consent to send what its manifest lists.
- **Two levels.** Family consent per feature decides what may send this household's data off the
  box. The existing `users.ai_enabled` switch decides whether a person uses AI. Background
  features need family consent; chat, bills, PDF import, embedding and document search also need
  the user's switch.
  One member can't consent for everyone, which fixes drift bug 4.
- **Consent covers what was shown.** `families.ai_consents` stores, per feature, the `sends:`
  keys the family admin agreed to. A feature counts as consented only while its current `sends:`
  list is within the agreed one. The column holds one entry per consented feature:
  `{ "categorize" => { "sends" => [...], "at" => "<ISO 8601>", "by" => "<user id>" } }`, so who
  consented and when is recorded (M5). For `embed`, whose manifest depends on the route,
  `sends:` resolves per adapter: `whole_documents` for a vector store endpoint, `document_chunks`
  for an embedding model, so moving `embed` to a vector store re-asks. That resolution is 7e's
  (`sends_for(:embed, family:)`), with its route-move confirm; 7d keeps one
  `depends_on_vector_store` entry (call by @josh-sanders, 2026-12-16). When a release makes a feature send more (for example
  categorization starting to send account names), that feature resolves to `:consent_outdated`
  until a family admin reviews it on the AI features page, and members get the usual notice when
  it's turned back on. A feature that sends less, or whose wording changes, isn't re-asked.
- **Consent migration** (7d: keeps what runs today, nothing more; call by @josh-sanders,
  2026-12-16). The background features (`categorize`, `detect_merchants`) are consented where
  an active admin has `ai_enabled`, which is the stand-in that gates them today, AI rules
  included. The user features (chat, bills, PDF import, Documents) are consented where any
  member has `ai_enabled`, except chat for families whose `assistant_type` is `mcp_only`. Shadow
  runs are consented where the stand-in holds and `categorization_shadow_rate` is above zero
  (section 8.2). Families with none of these start with every feature off.
- **New families start with every feature off.** Their first visit to the AI features page shows
  each row's manifest with "Turn on", and "Turn on all" for convenience. Members get one email
  for the background rows turned on together.
- **Members are told.** When a family admin turns on a background feature, every member gets an
  email (`AiConsentMailer`), because their transactions will be sent. Sure has no in-app
  notifications, so email is the one channel every member already has.
- **Tracing is a destination too** (call by @josh-sanders, 2026-12-12). In Langfuse's content
  mode, prompts and outputs, which carry the household's transactions, also go to the Langfuse
  host (Langfuse's cloud service unless `LANGFUSE_HOST` is set).
  - While that mode is on, the AI features page names it beside each feature's endpoints: "Also
    traced to: cloud.langfuse.com (prompts and answers)".
  - Turning it on is a change in where data goes, so it is part of what the family agreed to.
  - Metadata mode sends no content and isn't listed.
- **Where the data may go.** The AI features page shows each feature's manifest in plain language and
  the endpoints its route may use, marked local or cloud: "Categorization sends: transaction
  names and amounts, your category names. It may use: gpu (local), Anthropic (cloud)."
- **Routes are the only control over where a family's data goes** (call by @josh-sanders, 2026-12-17).
  A family with its own route for a feature is unaffected by the super admin's changes to the
  instance route. A family on the instance route follows it, from local to cloud included: that is
  what using it means. To keep its data local, a family customises its routes with local models only.
  Documents and comparisons always follow the instance's route: a family can only turn those off.
  - This replaces a checkbox per endpoint (`families.ai_blocked_endpoint_ids`). It was designed
    before family routes existed (7c), and would have been a second control over the same thing.
  - When a super admin deletes the last model in a family's own route, the route is set to Off ("Not
    configured"). It never falls back to the instance route (7c).
- **Own keys, models, routes and spending.** These ship first (7c), and the AI features page
  links to them:
  - **The keys page** (`/settings/ai/keys`) opens with a Spending card: spend on the server's
    keys against the operator's limit, and spend on the family's keys against its own limit,
    with a banner when any limit that affects the family is reached.
  - Each cloud endpoint has a "use our own key" field, masked like every key, and the family's
    models on endpoints it holds a key for.
  - Saving a key enqueues a probe with that key (the web never calls a model), and the result
    arrives by Turbo Stream.
  - An endpoint whose key is marked down says "Add your own key to use this endpoint".
  - **The routes page** (`/settings/ai/family_routes`) shows each feature as "Instance default" or
    "Customised", with "Customise", "Off" and "Reset to default".
- **Members.** The members section of the AI features page lists every member with a switch,
  on by default. It shows when the family has more than one member. A family admin can turn a member off but never on: turning AI on stays the
  member's own consent (`users.ai_enabled`). A member who is off sees "Your family admin has
  turned AI off for you" (`:blocked_by_admin`) instead of the consent prompt, and can't turn
  their own switch back on. It covers only AI the member starts (chat, bill suggestions, PDF
  import, document search). Background features still process the member's transactions,
  because they run on family consent; keeping a member's accounts out of them is out of scope
  (section 20). Guests are forced on today because the intro layout depends on chat; a guest
  who is turned off sees the same "AI unavailable" screen an `mcp_only` guest sees today.
- **Turning chat off** is chat's switch on the AI features page, like any other feature. It
  makes `chat` unavailable (`:no_family_consent`), and with it every chat entry point: the chat
  page, the API, "Dig in with AI" and the bills AI review. Every other feature is unaffected, and
  MCP keeps working, as it does today for `mcp_only` families. Chat mode only chooses built-in or external.
  Today `mcp_only` also turns off bill AI, because `User#ai_available?` returns false; that side
  effect goes away.
- **The confidence threshold gates only calibrated confidence.** Calibration is a fact about the
  model, so it's a model capability, `calibrated_confidence`, supplied by presets: the cloud `jev`
  preset declares it; `jev_local` and the LLM presets don't. The threshold stays a family
  preference (how much to trust automatically, F3), one number that works across models because
  only calibrated scales are compared with it.
  - An answer from a model with `calibrated_confidence` that falls below the threshold, or arrives
    with no confidence at all, isn't applied, and the transaction stays as Bayes and the rules
    left it. For cloud Jev this is exactly what `Family::AutoCategorizer#withhold?` does today.
  - Answers from other models (LLMs, a self-hosted judge not yet checked) stay ungated.
  - Any confidence a model returns is recorded in `DataEnrichment.metadata` and `Ai::Comparison`.
    The health page's per-model agreement figures (section 13) show whether a self-hosted judge's
    confidence tracks agreement, which is what an admin checks before ticking
    `calibrated_confidence`.
- **No family provider choice.** `categorization_provider` and the `ASSISTANT_TYPE` and
  `CATEGORIZATION_PROVIDER` ENV overrides are removed. Jev is an entry in a route like any other
  model. From 2d until PR 7 the choice is one instance-wide setting that the deprecated ENV path
  reads (call by @josh-sanders during development of PR #4440, in 2d's plan).
- **Known limitation:** family consent covers every account in the family, including accounts not
  shared with every member. Filtering each feature's input by account owner belongs to the domain
  workflows, not the plumbing.

## 7. Transports — one structured-output primitive each

Every transport, Jev's included, is a thin adapter over `ruby_llm`: 2.1.1 from PR 2 and 2.2 from
PR 5, pinned at the end of this work (section 19,
[`rubyllm-spike-report.md`](rubyllm-spike-report.md)). Adopted by @josh-sanders
during development of PR #4440; like every product decision it stays open to evidence. Jev goes through RubyLLM's `judge`, which reaches
TypeSafe-style servers on 2.1.1 and OpenRouter's decisions gateway from 2.2, at fixed paths only.

```ruby
class Ai::Transport::Base
  # Request = Data.define(:model, :instructions, :input, :schema, :schema_name, :max_tokens, :reasoning_effort, :attachments, :metadata)
  def generate(request)            = raise NotImplementedError   # → Response(json:, usage:, raw_id:)
  def converse(request, &on_chunk) = raise NotImplementedError
  def judge(state:, questions:)    = raise NotImplementedError
  def embed(texts)                 = raise NotImplementedError
  def probe(model)                 # health probes reuse the production path (fixes drift bug 6)
end
```

| Transport | `generate` strategy |
|---|---|
| `Compatible` with `responses_api` | `responses.create` + `text.format = json_schema, strict: true` |
| `Compatible` without it | chat completions with the route's `json_mode` (the entry's override, otherwise the endpoint's) (`strict` → `json_object` → `none`). `auto` moves along the chain when the answer doesn't parse or the null ratio exceeds 50%; a 400 about the JSON mode retries once in `none` (below); a 400 about anything else (an unsupported attachment, a missing model) ends the chain, since the next mode would resend the same request. Tolerant parsing (`<think>`, fenced JSON); a schema example is appended in `none` mode. |
| `Anthropic` | RubyLLM's `with_schema`, which sends Anthropic's native structured output (`output_config`), so both transports make the same call (call by @josh-sanders during development of PR #4440, gated on a live check with a funded key). If a current Claude model refuses it, the fallback is today's: one tool whose `input_schema` is the schema, forced, or `auto` with one reminder retry for models that reject a forced tool (#4513). |
| `Jev` | doesn't implement `generate`; implements `judge` |

- **Reasoning effort.** `Compatible` sends the route entry's `reasoning_effort` as
  `reasoning: { effort: }` on the Responses API and `reasoning_effort` on chat completions, and
  leaves it out when unset. When a request with `response_format` or an effort gets a 400, the
  JSON-mode fallback retries once without both, as `main`'s 400 retries do (#3605 made them drop
  the effort as well); a retry after unusable output keeps the effort.
- **JSON mode per feature on the deprecated ENV.** `main` asked an OpenAI-compatible server for
  `json_object`, with no schema, for bill setup and PDF extraction, and for a strict schema
  elsewhere. In `auto`, `Ai::LegacyEnvConfig` keeps that by setting those two features' route
  entries to `json_object`; PR 7a's tables carry it as each entry's JSON mode, which an admin can
  change in 7b (call by @josh-sanders, 2026-11-23, after @luis-ibanez's review found them losing
  `json_object` on servers that refuse strict schemas). Probes never send it. `Anthropic` ignores it for now.
- **Each attempt has a time budget**, as well as the turn. The `auto` chain multiplies a slow
  model's time: on CPU, three attempts at one statement took 26 minutes (spike, WeVisOne).
- **Attachments.** `Request#attachments` carries files: page images or a PDF (section 8.1). A
  route that sends images needs `vision`; the router checks it before sending, because a
  llama.cpp server without a vision projector answers images with a 500, which would count as an
  outage. RubyLLM sends a PDF as a `file` part to every OpenAI-compatible server, and only
  OpenRouter accepts it (and bills parsing it, even for free models); llama.cpp and Gemini's
  compatible API refuse it. The adapter turns off RubyLLM's upload of large files to a
  provider's Files API (`auto_upload_large_files = false`), where a statement would stay until
  deleted (call by @josh-sanders during development of PR #4440). #1985 already sends the PDF inline, and the presets' provider PDF limits
  keep it within what each provider accepts inline; a bigger file goes to the text layer. The `.ai` event records each file's name and size, never its bytes.
- `Compatible` also implements `embed` and the vector store calls, and its agent mode for chat on
  an agent endpoint. It replaces `Provider::Openai`, the compatible code paths and
  `Assistant::External::Client`.
- **`Ai::Transport::Http` builds every client.** It applies the endpoint's timeout and extra
  headers, and it resolves the proxy once (`HTTPS_PROXY`, then `HTTP_PROXY`, honouring
  `NO_PROXY`) and passes it to every client, including Anthropic's. A contract test checks that
  every transport uses it. The `# pipelock:ignore` annotations collapse into this file and the
  config loader. The resolver skips loopback addresses, as Ruby's own lookup does; the spike
  found Sure's sends `127.0.0.1` and `localhost` to the proxy. `NO_PROXY` matches a host exactly
  as written (`127.0.0.1` doesn't cover `localhost`), which the settings help says.
- **What the RubyLLM adapter sets** (spike, "Small fixes in Sure's adapter"): the system role for
  both the `:openai` and `:openrouter` providers (`openai_use_system_role`), an explicit
  `protocol:` (`:openai` defaults to the Responses API, a bare 404 on other compatible servers),
  OpenRouter's app name and URL, `max_retries` and `request_timeout` from the endpoint, and a
  check that `embed` returns one vector per text. The turn deadline is checked in the stream
  callback, because Faraday's timeout is per read; the final round declares the tools with
  `tool_choice: none`.
- **Anthropic batches are token-sliced** like the others, using the model's `context_window`.
- **Jev fans out inside one call.** Jev's API takes one transaction per request, and each request
  is latency-bound (~400–550 ms), so `judge` runs a batch on a bounded pool of
  `parallel_requests` threads (default 8, today's `DEFAULT_CONCURRENCY`): about 1.6 s for 25
  transactions instead of about 12 s. Everything above the transport sees one batch call, as it
  does for an LLM. Cloud Jev has no gate. A self-hosted Jev's requests go through RubyLLM, so
  they pass its host's gate like any other (section 11); the gate admits `parallel_requests` of
  them at once, and a chat on the same host interrupts nothing, because a Jev request is short
  (~0.5 s) and isn't streamed.
- **A self-hosted Jev-compatible server** is the same transport with the `jev_local` preset. Its
  `parallel_requests` defaults to 1, because 8 at once would overload the host's GPU or CPU (H2).
- **https only for cloud endpoints.** Today `Provider::Jev.endpoint_allowed?` refuses http except
  on loopback, which rules out `http://jev:8080` on a compose network. `AiEndpoint` now requires
  https for `cloud` endpoints of every protocol and allows http for `local` ones, as `compatible`
  endpoints already do. A private network is the operator's call; financial data and keys on the
  public internet still need TLS.
- **Transports run only inside the AI capsules** (`ai` and `ai_chat`). In development and test,
  `Base` raises when it's called anywhere else: a web thread, a rule job, a default-queue job. An
  LLM call added in the wrong place fails its tests, and every call goes through the sequencer.
  Evals and console sessions opt in explicitly with `Ai::Sequencer.outside_capsule { ... }`, which takes the gate in
  their own process and is never used in app code (the cop allow-list is `lib/eval/**`).

## 8. Generations, shadow runs and prompts

### 8.1 `Ai::Generation` — the file a coding agent copies

A feature is declared, not implemented. This replaces both `Provider::Openai::BillSetupSuggester`
(169 lines) and `Provider::Anthropic::BillSetupSuggester` (178 lines):

```ruby
# app/models/ai/generations/suggest_bill_setup.rb
class Ai::Generations::SuggestBillSetup < Ai::Generation
  feature :bill_setup                      # → routing table row: lane, needs, consent, data manifest
  prompt  :bill_setup                      # default → app/prompts/bill_setup.txt.erb (section 8.3)

  SCHEMA = {
    type: "object",
    properties: {
      name:          { type: %w[string null] },
      amount:        { type: %w[number null] },
      frequency:     { type: %w[string null], enum: RecurringTransaction::FrequencyPreset::PRESETS + [ nil ] },
      day_of_month:  { type: %w[integer null], minimum: 1, maximum: 31 },
      weekday:       { type: %w[integer null], minimum: 0, maximum: 6 },
      month_of_year: { type: %w[integer null], minimum: 1, maximum: 12 },
      category_name: { type: %w[string null] },
      bill_type:     { type: %w[string null], enum: [ "bill", "subscription", "installment", nil ] },
      autopay:       { type: %w[boolean null] },
      confidence:    { type: %w[number null], minimum: 0, maximum: 1 },
      rationale:     { type: %w[string null] }
    },
    required: %w[name amount frequency day_of_month weekday month_of_year category_name bill_type autopay confidence rationale],
    additionalProperties: false
  }.freeze
  schema SCHEMA

  def initialize(charges:, categories:, current_config: nil)
    @charges, @categories, @current_config = charges, categories, current_config
  end

  def prompt_locals = { configure_mode: @current_config.present? }

  def input
    lines = @charges.map { |c| "- #{c[:date]} #{c[:amount]} #{c[:name]}" }
    <<~TEXT
      CHARGE HISTORY (date amount description):
      #{lines.join("\n")}

      AVAILABLE CATEGORIES: #{@categories.join(", ")}
      #{"CURRENT CONFIGURATION:\n#{@current_config.to_json}" if @current_config.present?}
    TEXT
  end
end
```

`Ai::Generation#call` is the only place that does these things, in this order:

1. `Ai::Router#resolve(feature)`. Unavailable returns `Ai::Result.unavailable(reason)`.
2. Stop if `cancelled` returns true.
3. `Ai::Sequencer.run(plan) { |route| ... }` picks the route (section 11). Inside the block, because
   the prompt belongs to the chosen route entry and the batch size to the chosen model:
   - render the prompt: `Ai::Prompt.for(key, route:, family:, locale:)`, which applies the
     precedence and locale rule in section 8.3;
   - take the next batch when the feature declares `batch`, sized by the model's `batch_size` and
     `context_window` (this moves `Provider::Openai::BatchSlicer` here, for every transport);
   - call `route.transport.generate(request)`. On a local host the request passes the host's
     gate (section 11); if an interactive call interrupts it (`Ai::Error::Preempted`), the same
     request waits for the gate again and is sent again, with no failover and no attempt counted.

   On a failover or escalation error, move to the next route in the list that isn't marked down,
   whatever its endpoint, until one answers or none is left (section 5.4). Coercion and
   validation (step 4) run inside this loop, so invalid output can escalate.
4. Coerce and validate the JSON against `schema` (`Ai::Schema`): `"null"` → nil, numeric strings →
   numbers, unknown enum values → nil, invalid → `Ai::Error::InvalidOutput`.
5. `ActiveSupport::Notifications.instrument("generate.ai", feature:, route:, usage:, error:, family:, correlation_id:, shadow: false)`.
6. If the call succeeded, the feature has a shadow route and the family has opted in to it
   (section 8.2), sample the instance's shadow rate for the feature (`Setting.ai_shadow_rates`;
   before PR 7, the family's rate as today) and, on a hit, enqueue `Ai::ShadowJob`.
7. Return `Ai::Result`. The job enqueues the remaining batches (section 11).

`call` always returns an `Ai::Result`. `call!` returns the value or raises the `Ai::Error`; jobs
use `call!` so `retry_on` and `discard_on` work (section 9). There is no per-feature failure
option. Batched features declare how batch outputs combine, for example
`merge :categorizations, by: :transaction_id`.

**Batches.** `batch :transactions` names the initializer keyword that holds the items. Inside the
sequencer block, once the route is known, the plumbing:

1. slices that list with `Provider::Openai::BatchSlicer`'s rule, moved to `Ai::Batch`: at most the
   model's `batch_size` items (where the feature caps item count), and at most the tokens that fit
   in `context_window` minus `max_output_tokens`, estimated from the rendered prompt plus each
   item's own cost;
2. builds a copy of the generation holding only the first slice (`with_items(slice)`), so `input`
   only ever sees one batch;
3. runs that copy, and returns the rest as `Ai::Result#remaining`.

`call(batches: 1)` runs one batch and is what jobs use (small batches, section 11). Plain `call`
runs every batch in turn and merges the outputs; evals and tests use it.

**One way to fit the model, for every feature** (call by @josh-sanders during development of PR #4440). Today the prompt path slices
transactions to fit (`BatchSlicer`), and PDF import's image path sends only the first five pages,
a limit #808 set "to avoid token limits" when every page went in one request. `Ai::Batch` serves
both:

- **Each item knows its cost.** A transaction or a text-layer chunk is costed by the token
  estimator, as today. A page image is costed by the provider's rule (OpenAI at high detail: 85
  tokens plus 170 per 512-pixel tile, about 1,100 for a 150-dpi Letter page; Anthropic: width ×
  height ÷ 750; Gemini: a fixed amount per image), and for a local vision model by a figure its
  preset gives, with a cautious default. Pages batch like transactions: as many as fit, so there's
  no page limit. #808's fixed 3,000-character text chunks become chunks sized to the model.
- **A batch that overflows is split, not guessed better.** Estimates are rough (the spike's
  estimator said 15,085 tokens where tokenizers said 10,737 to 12,418), and output is the larger
  risk: a batch of pages can hold more transactions than `max_output_tokens` allows. When a call
  fails with `ContextTooLong`, or its answer stops at the output limit (`finish_reason` length,
  Anthropic's `max_tokens`, which today's extractor only logs), `Ai::Batch` halves the batch and
  sends both halves on the same route. An answer cut off mid-JSON is split the same way instead of
  escalating as `InvalidOutput`.
- **Only an item that can't fit on its own escalates**, to the next route (section 5.4). For a
  PDF, a page that no route can take marks the statement partial: coverage and reconciliation
  don't treat it as complete (#1382, #3105).
- `batch_size` still caps how many transactions go in one call (section 11); pages are limited by
  tokens only. A per-page price for cloud OCR models (Mistral and Cohere bill per page) waits for
  an issue; until then their cost shows only when the provider reports it.

**Generation or judgement.** A feature may declare both, as `categorize` does. The router keeps a
route if its model meets either set of needs (`structured_output` for the generation, `judge` for
the judgement). The plumbing picks the class per route: the judgement for a `judge` model, the
generation otherwise, so failover from Jev to an LLM switches class. Both return the same value
shape (`{ categorizations: [{ transaction_id:, category_id:, confidence: }] }`); the judgement maps
Jev's `DecisionSet` into it. The domain sees one shape and applies the threshold by the serving
model's `calibrated_confidence` (section 6), which `Ai::Result#route` carries.

**The requester: the domain side of a feature.** Every generation and judgement feature has one
requester, a domain class that rebuilds itself from job arguments, makes the generation and
applies the result. `Ai::GenerationJob` talks only to the requester, so it never knows what
categorizing or
reading a PDF means:

```ruby
# app/models/ai/requester.rb
module Ai::Requester
  extend ActiveSupport::Concern
  class_methods do
    def ai_feature(key) = Ai::Requesters.register(key, self)
    # def from_ai_job(ids:, **args)  rebuilds the requester; job arguments are ids, never records
  end
  # def ai_generation           → the generation (or judgement) for the requester's remaining items
  # def ai_cancelled?           → true when the user cancelled (section 12); default false
  # def apply_ai(result)        → writes through the domain (enrich_attribute, broadcast); returns a count
  # def ai_finished(count)      → once, after the last batch: RuleRun, completion hook
  # def ai_failed(error)        → once, when the job gives up: RuleRun, domain status
end

# app/models/family/auto_categorizer.rb (domain) — the requester of :categorize
class Family::AutoCategorizer
  include Ai::Requester
  ai_feature :categorize

  def self.from_ai_job(ids:, family_id:, rule_run_id: nil)
    new(Family.find(family_id), transaction_ids: ids, rule_run: RuleRun.find_by(id: rule_run_id))
  end

  def ai_generation
    Ai::Generations::CategorizeTransactions.new(transactions: categorizable(@transaction_ids), categories: family.categories)
  end

  def apply_ai(result) = apply_categorizations(result.value[:categorizations], route: result.route)  # enrich_attribute source: "ai"; withhold? as today
  def ai_finished(count) = (@rule_run&.complete_job!(modified_count: count); after_ai_applied(@transaction_ids))
  def ai_failed(error)   = @rule_run&.fail_job!(error: error.message, source: "ai", transaction_ids: @transaction_ids)
end

# app/jobs/ai/generation_job.rb — the whole job
class Ai::GenerationJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(arguments.first) }

  def perform(feature, args, applied = 0)
    requester = Ai::Requesters.fetch(feature).from_ai_job(**args)
    result    = requester.ai_generation.call!(batches: 1, cancelled: -> { requester.ai_cancelled? })
    applied  += requester.apply_ai(result)
    if result.remaining.any?
      self.class.perform_later(feature, args.merge(ids: result.remaining_ids), applied)   # back of the queue
    else
      requester.ai_finished(applied)
    end
  end
end
```

`Ai::GenerationJob` also calls `requester.ai_failed(error)` when it discards the job or runs out of
retries, so a `RuleRun` never stays pending. The requesters: `Family::AutoCategorizer` (`categorize`),
`Family::AutoMerchantDetector` (`detect_merchants`), `ProviderMerchant::Enhancer`
(`enhance_merchants`), `PdfImport` (`extract_pdf`), `RecurringTransaction::Suggestion`
(`bill_setup`, section 12) and `VectorStore` (`embed`). Chat isn't a generation: it has
`ChatResponseJob` and `Ai::Conversation` (section 8.4).

**Generations run only in AI jobs, never synchronously elsewhere.** Rules are background work, so
a rule action that needs AI queues an `Ai::GenerationJob`, as `auto_categorize` does today; it
never calls a model inside the rule job.

**Provenance of applied results.** When the domain applies an AI result through
`enrich_attribute(..., source: "ai")`, the `DataEnrichment.metadata` records the route (endpoint
and model) and the confidence, as Bayes already records its confidence and settings digest. Each
transaction can then show which model set its category (U4).

**A completion hook.** After a job applies a generation's results, it calls the requester's
hook, for example `Family::AutoCategorizer#after_ai_applied(transaction_ids)`. The plumbing only
promises the hook. A rule that should run only after an AI rule is a rule-runner feature built on
it, in its own PR (section 20).

**PDF import (`extract_pdf`).** The spike ran two public sample statements (an OCR'd one and a
scan) through every server it had (spike: "Bank statements as PDFs" and "OCR on llama.cpp").
- **One input step before `generate`** replaces today's three per-provider classes. Auto
  (call by @josh-sanders during development of PR #4440) keeps #3191's text-first order and #1985's native PDF:
  1. the PDF itself when the model has `documents` and the file is within the provider's PDF
     limits, which each preset records (bytes and pages; Anthropic 32 MB or 100 pages);
  2. otherwise the text layer (`Pdf::TextExtractor`, #4054), in chunks sized to the model's
     context window, as #808 intended for small models, with rows deduplicated across chunk
     boundaries (#846);
  3. when the text layer is empty or the extraction fails its checks: page images if the model
     has `vision` (rendered at 150 dpi and sent at high detail; today's OpenAI path sends
     `detail: "low"`, which shrinks a page to 512 pixels), or OCR then text if the route has an
     OCR entry;
  4. otherwise the extraction is offered for review, flagged, or `Unavailable` (`no_text_layer`)
     for a scan nothing can read, so an empty text layer is never sent.

  `Pdf::TextExtractor` is also what chat's `get_document_text` (#3422) should read through, as
  recommended on #3422. That tool makes no AI call. From 2e its note on a scan stops saying there
  is no OCR, and suggests importing the statement with "Read as" set to OCR.

  The spike backs the order: the text layer gave capable models 13/13, page images read both
  statements completely on every vision model tried, and the checks caught every wrong answer.
- **Auto tunes itself per account** (call by @josh-sanders during development of PR #4440). Each import records how it was read and whether
  the extraction passed its checks. The next statement for the same account and route model starts
  from the way that last passed, so a bank whose statements need images doesn't pay for a failed
  text attempt each time. When that way fails, Auto falls back through the order and the new
  success becomes the start; a new model starts afresh. It's a lookup, not a model, and needs no
  setting.
- **Read as, per upload** (call by @josh-sanders during development of PR #4440). The PDF import form, and `import_bank_statement`'s optional
  argument, offer Auto (the default), PDF, Images, OCR and Text. An option the route can't do is
  greyed out with the reason: PDF needs a model with `documents` (it accepts a PDF itself, which
  RubyLLM can't tell for an OpenAI-compatible server), Images need `vision`, OCR needs an OCR route
  entry. A badly read statement can be read again another way without changing the config. Every
  option sends the uploaded document, which PDF import's consent covers.
- **Checks on every extraction**, which need no answer key: the opening balance plus every
  transaction makes the closing balance; every amount appears in the text the model read; and the
  date of at least half the rows is the last date printed shortly before that row's amount. On
  every recorded extraction they passed all 14 right ones and failed all 12 wrong ones. A failing
  extraction is offered for review, never dropped (call by @josh-sanders during development of PR #4440, after #3105's "nothing disappears
  silently" and #1753's review before import): its rows show with the failed checks above them,
  and publishing asks for confirmation. The balance check uses the opening and closing balances
  `AccountStatement::TextMetadataParser` (#4054) read from the text when it found them, the
  model's otherwise, since models write figures to fit. The date threshold is tuned on two statements, a
  heuristic to revisit. A check that each date falls in the statement's period was tried and
  dropped: models write the period to fit their dates.
- **OCR is a two-step route, local or cloud** (call by @josh-sanders during development of PR #4440). An OCR route entry, a model with
  `ocr`, transcribes the pages; then the route's text model extracts, through the same chunks and
  checks as the text layer. It can be either kind:
  - **a local OCR model reading page images through chat**, with a prompt per model (models
    differ: one GGUF's chat template writes the model card's prompt, another's doesn't).
    Unlimited-OCR-2 then Qwen3.6 read both statements completely on CPU, as #808 wanted for small
    local models. One llama.cpp server holds one model at a time, so the transcribe step is its
    own route entry, usually on its own endpoint;
  - **Mistral or Cohere through `RubyLLM.ocr`**, which returns markdown per page, for installs
    without a GPU. They get presets, and the `compatible` transport gains an `ocr` call on
    RubyLLM's `:mistral` and `:cohere` providers. The spike had no key for them; PR 2e ships
    them with stubbed tests, marked untested live until someone records cassettes with a key
    (call by @josh-sanders during development of PR #4440). RubyLLM 2.1.1's Cohere call takes one
    page image at a time, and OCR reports pages, not tokens.
  - **Configured from PR 7.** The deprecated ENV builds no OCR entry and gets no new variable
    (section 4.7), so until PR 7's tables an install reads a scan through page images on a vision
    model, and "Read as: OCR" is greyed out (call by @josh-sanders during development of PR #4440).
- **Rendering pages with a hardened `pdftoppm`** (call by @josh-sanders during development of
  PR #4440, keeping #3275's choice and its concrete failure reason). A child process keeps poppler out of the worker's memory only if
  hardened: an empty environment
  (today the child inherits the worker's API keys and database URL), its own process group
  killed on a timeout, CPU and memory limits, a page range (today every page is rendered to send
  five), and a size check after rendering, because `pdftoppm` writes a 1×1 page and exits 0 when
  it can't allocate one. A page over 25 million pixels is refused before rendering. `ruby-vips`,
  already bundled, would render in process but needs Active Storage's block on libvips's PDF
  loader lifted while it runs.

### 8.2 Shadow runs

A shadow run is the same generation or judgement, run on the `shadow_<feature>` route, as an
ordinary queued job in the background lane. Categorization is the only feature that declares one
today, but nothing about it is categorization-specific.

```ruby
class Ai::Generations::CategorizeTransactions < Ai::Generation
  feature :categorize
  prompt  :categorize_transactions
  schema  SCHEMA
  batch   :transactions
  merge   :categorizations, by: :transaction_id
  # item → [value, confidence]; ids, not names, so renamed or duplicate categories still compare
  shadow  compare: ->(value) { value[:categorizations].to_h { [ _1[:transaction_id], [ _1[:category_id], _1[:confidence] ] ] } }
end

class Ai::Judgements::CategorizeTransaction < Ai::Judgement
  feature :categorize
  shadow  compare: ->(decisions) { decisions.to_h { [ _1.transaction_id, [ _1.category_id, _1.confidence ] ] } }
end
```

- **Any feature, as its own job** (call by @josh-sanders during development of PR #4440). Any generation or judgement can declare `shadow`;
  `categorize` is the only one that does at first.
- **The operator's experiment, the family's data** (call by @josh-sanders during development of PR #4440). `shadow_categorize` has its own model
  list. Whether shadow runs reach Jev, Anthropic or a second local model is the super admin's
  choice, and so is the rate: `Setting.ai_shadow_rates`, set beside the `shadow_categorize` route.
  But a shadow run shows the family's data to a second model, often another company, so each
  family opts in separately: under the Categories row (and any row whose feature declares a
  shadow), the AI features page has a switch, "Let the instance compare a second model on this
  data", off by default, whose manifest names where the second model runs. It's its own consent
  key (`shadow_categorize`), so without it the router answers `:no_family_consent` and no shadow
  job is enqueued. The second model is always the instance's: a
  family can only turn the comparison off.
- **Before PR 7, the rate stays where it is** (call by @josh-sanders during development of PR #4440). PR 2d replaces only the mechanism (its
  own job, any feature, `Ai::Comparison`); the job reads today's
  `family.effective_categorization_shadow_rate`, which is enough while `categorize` is the only
  feature with a shadow. So until PR 7, shadow runs behave exactly as today, including
  `CATEGORIZATION_SHADOW_RATE` applying to every family. PR 7 moves the rate to
  `Setting.ai_shadow_rates` together with each family's opt-in, and its consent migration turns
  the switch on for every family with a non-zero `categorization_shadow_rate`.
- **Same model allowed.** Nothing requires the shadow to use a different endpoint or model.
  Same-model experiments are first-class:
  - a different prompt: `{ model: gpu/qwen3-8b, prompt: categorize_transactions_trial }` runs
    the `app/prompts/categorize_transactions_trial/` folder against the live prompt;
  - a different JSON mode: `{ model: gpu/qwen3-8b, json_mode: json_object }` against the
    endpoint's `strict`;
  - a different reasoning effort: `{ model: openai/gpt-5.4-nano, reasoning_effort: high }`
    against the live `low`;
  - the identical route twice, which measures how repeatable the model is.
- **Asynchronous.** The job gets the primary output and a fingerprint of the input actually sent
  as arguments: each item's id and a digest of it, and a digest of the rest of the input (the
  categories). Never the items: job arguments sit in Redis and the Sidekiq UI, and the items are
  the family's data. The feature's requester rebuilds the items from their ids
  (`ai_shadow_generation`), read as they are now, because the primary's answers are already
  applied and locked. An item whose digest no longer matches (edited while the job waited) is left
  out of both sides, and a changed rest of the input skips the run, so a comparison never sets an
  answer about the old text against one about the new. It never holds the AI thread for the
  primary job (drift bug 8).
- **Same pipeline, never applied.** The job emits the normal event with `shadow: true`, so usage,
  Langfuse and the debug log need no extra code, and the usage page shows shadow spend separately.
  Only `ComparisonSubscriber` sees the result: the job emits one `compare.ai_shadow` event with
  both sides' compared values (the `generate.ai` and `judge.ai` events carry the raw answer before
  coercion, one per batch piece). It writes one `Ai::Comparison` row per item:
  `feature, family, subject (polymorphic: the transaction), primary_route, shadow_route,
  primary_value, shadow_value, primary_confidence, shadow_confidence, agreed`. Values are ids, and
  confidence is null when a model gives none. Each route is stored as jsonb with its endpoint,
  model and any overrides, so a comparison reads "strict vs json_object" or "default prompt vs
  trial prompt", not the same route twice. `CategorizationComparison` rows migrate into
  `Ai::Comparison`.
- **Never written to the transaction.** Shadow results live only in `Ai::Comparison`, which feeds
  the agreement figures on the health page (section 13). They have two audiences (call by
  @josh-sanders, 2026-12-16, 7e): a family admin sees the household's agreement and recent
  disagreements under the Categories row of the AI features page; the operator sees only totals
  by confidence band on the health page, never a family's transactions. They're never written to
  `DataEnrichment` or to `transactions.extra`, which holds provider namespaces written by bank
  sync (`Account::ProviderImportAdapter`) and a few app markers such as goal pledges.
- **Never for conversations.** A chat turn can run write tools, so `Ai::Conversation` can't
  declare `shadow`.

### 8.3 Prompts

**One home.** Every prompt Sure writes lives in `app/prompts/`: the generation prompts (moved from
the provider workers' heredocs, which are deleted), the chat system prompt (from
`Assistant::Configurable`), and the chat messages Sure drafts for a user: the "Dig in with AI"
prefill (from i18n) and the bills AI review (`Bills::AiReviewsController::REVIEW_PROMPT`). i18n
holds UI text only, never prompt text. Tool descriptions stay in the tool classes.

**ERB, with overrides as data.** Prompt files are ERB, rendered by RubyLLM's `render_prompt`
(in 2.1.1): `app/prompts/<name>.txt.erb`, with partials for shared rules
(`<%= render "shared/money_rules" %>`) and locals for what Sure fills in (`Chat#prompt_locals`:
date, currency, accounts). Prompt files are application code, reviewed like code. A family
override is never compiled: ERB runs Ruby, and a family admin isn't trusted with the server
(`<%= ENV["OPENAI_ACCESS_TOKEN"] %>` would send the instance's key to the model). The override is
plain text passed to the feature's template as a local and inserted with `<%= %>`, so the parts
Sure adds around it today (chat's session context) stay in the template. Today's overrides have
no placeholders, so nothing is lost. @josh-sanders chose this during development of PR #4440, over `%{}`
everywhere and over a logic-less template language for both.

**Names.** A prompt is a folder, `app/prompts/<name>/`, holding `instructions.txt.erb` (the
system prompt) and `input.txt.erb` (the user message), as RubyLLM's agents keep
`app/prompts/<agent>/instructions.txt.erb` (call by @josh-sanders during development of PR
#4440, in 2c's plan). The default for a feature is `<key>/` (`categorize_transactions/`). Any other name is just a name: a shorter prompt for a
small model, or a trial prompt for a shadow run, is a file the route entry names
(`prompt: categorize_transactions_short`). The only naming convention is the locale suffix.

**Today's prompts, word for word** (call by @josh-sanders during development of PR #4440). Today one feature can have several prompts:
categorization, merchant detection and merchant enhancement each have OpenAI's detailed prompt,
a simplified one for custom OpenAI-compatible servers, and Anthropic's own. PR 2c moves each of
them into its own folder unchanged (`categorize_transactions/` for OpenAI's,
`categorize_transactions_simple/`, `categorize_transactions_anthropic/`, and so on
for each feature that has variants), and the presets name the right one for each route entry:
`openai` the detailed prompt, `anthropic` Anthropic's, every other `compatible` preset the
simplified one. `Ai::LegacyEnvConfig` does the same for today's ENV, so every install sends
exactly what it sends today. The one change is in Anthropic's prompts, which lose the sentence
naming the tool they returned through once `with_schema` replaces the tool (section 7; a golden
test lists it). Merging the variants is a later PR of its own, gated by the
recorded evals (section 17).

**Which prompt runs.** The first that applies:

1. the family's override, for keys a family can override (below), inserted into the feature's
   template as text;
2. the route entry's `prompt:`, set by the super admin;
3. the feature's default, `<key>.txt.erb`.

**Locale.** For whichever folder was chosen in steps 2–3, Sure looks for `<name>/instructions.<locale>.txt.erb` (and `input.<locale>.txt.erb`) and
falls back to `<name>.txt.erb`. The locale is the user's when a user started the work (chat, bill
setup, PDF import, the dig-in prefill), otherwise the family's (background work). For a German
user, `categorize_transactions/instructions.de.txt.erb` is used if it exists, otherwise `categorize_transactions/instructions.txt.erb`.
Translations are optional files; today only the dig-in prefill has one
(`insight_dig_in/instructions.de.txt.erb`, moved from `de.yml`). A family override isn't localised: the family
wrote it in the language it wants.

**Validation.** A route entry that names a prompt whose `<name>.txt.erb` doesn't exist fails
validation in the UI and stops the boot for `AI_CONFIG`; it's never silently replaced.
`Ai::Comparison`'s route jsonb records the prompt that actually ran (family override, named file
or default, and the locale file), so a shadow comparison shows which prompts were compared.

**Overrides.** Moving a prompt into a file doesn't make it overridable. Only the keys below can be
overridden by a family.
- `Family::AiPromptable` stays as the storage layer, with one override per feature instead of one
  per provider:

| Old key | New key |
|---|---|
| `categorizer_openai`, `categorizer_anthropic` | `categorize_transactions` |
| `merchant_openai`, `merchant_anthropic` | `detect_merchants` |
| `chat_system` | `chat_system` |
| `insight_dig_in` | `insight_dig_in` (a chat prefill, not a generation prompt) |

- Data migration: keep the override that matches the family's current provider. If both exist and
  differ, keep the active one, record the other in `DebugLogEntry` and show it once on the prompts
  page.
- Features with no override today (bill setup, enhance merchants, PDF, the bills AI review) get a
  prompt file but stay without an override.

### 8.4 `Ai::Conversation` — chat

> PR 6's delivery plan is [`pr-6-chat.md`](pr-6-chat.md): migrations, PR split and tests. Spikes
> A–E (2026-12-03, [`chat-storage-spike-report.md`](chat-storage-spike-report.md) part 2) settled
> what this section used to leave open.

Chat isn't a generation: it streams, calls tools in rounds and continues a history. It runs on
RubyLLM's persisted chat (`acts_as_chat owner: :family` on `chats`, `acts_as_message` on
`messages`, one `Message` model with the gem's `role`; STI goes). A tool loop has three parts,
owned in different places:

| Part | What it does | Who owns it |
|---|---|---|
| The driver | Round cap, last round without tools, turn deadline, failover only before the first chunk, the empty-answer guard, trimming old turns | Sure: `Ai::Conversation`, through `complete` |
| Running a turn | The claim and its heartbeat, tool execution in threads, approvals as questions, steering messages, cancel, resuming a turn whose tool calls have no results | RubyLLM: the persisted chat's `complete` |
| The definition | Tools and tool options | `Ai::Conversation::ChatAgent < RubyLLM::Agent`; the route supplies model, context and prompt each turn |

`ChatResponseJob.perform_later(chat)` runs `Ai::Conversation#respond` on `ai_interactive`, in the
`ai_chat` capsule:

```ruby
# app/models/ai/conversation/chat_agent.rb
class Ai::Conversation::ChatAgent < RubyLLM::Agent
  # No model, context, instructions or fallbacks: the route supplies the first three each turn,
  # and failover is Sure's (section 5.4).
  chat_class Chat
  tool_options concurrency: :threads
end

# app/models/ai/conversation.rb
class Ai::Conversation
  def respond(chat, user:)
    # 1. Ai::Router#resolve(:chat): the family's chat mode picks model or agent routes (5.3).
    # 2. The endpoint's RubyLLM context and provider slug (one registered slug per Sure endpoint,
    #    with config.<slug>_protocol), which carries the host's gate (section 11).
    # 3. with_model on the record before every turn (assume_model_exists isn't stored); a chat
    #    is built with its model before it's saved, or it gets RubyLLM's default.
    # 4. Instructions from Ai::Prompt.for (8.3); tools SureTool.wrap(Assistant.function_classes(user)).
    # 5. with_context_budget(window:, per_request: 0.7), then whole old turns dropped from
    #    to_llm.messages in steps (rows stay), so a long chat on a small model goes on.
    # 6. complete under with_tool_options(rounds: cap); on ToolRoundLimitError one more complete
    #    with choice: :none; the turn deadline through chat.cancel from a timer. Failover only on
    #    an error before the first chunk.
    # 7. converse.ai through UsageSubscriber, served-daily usage once per turn, the route on the
    #    message, and reply_error when the answer is empty (finish_reason max_tokens).
  end
end
```

What happens to today's chat classes in PR 6:

| Today | After PR 6 |
|---|---|
| `Assistant.for_chat`, `config_for`, `available_types`, `implementation_for` | Deleted. `Assistant.function_classes` stays: it lists chat's tools, with today's preview and guest filtering |
| `Assistant::Base`, `Builtin`, `Provided`, `Responder` | Deleted; `respond` drives the turn and RubyLLM runs the tools. `Usage.capture("ai_assistant_served_daily")` (#4295) moves into `respond`, once per turn |
| `Assistant::FunctionToolCaller` | Stays: domain work. `SureTool` calls each function through it, never raises (a raising tool leaves its round open and runs again on the next `complete`), and returns `JSON.generate(result)`, because a Hash result is HTML-escaped on the way out (crmne/ruby_llm#1832) |
| `Assistant::HistoryTrimmer` | Its turn dropping moves into `Ai::Conversation`; `with_context_budget` trims tool results only. `TokenBudget` and `TokenEstimator` stay |
| `Assistant::Configurable` | The prompt text moves to `app/prompts/chat_system/instructions.txt.erb` under a byte-equality test; its values become `Chat#prompt_locals` (PR 6f, after 6a) |
| `Assistant::External`, `External::Client` | Deleted (6d); the `compatible` transport's agent mode, with OpenClaw's headers and a session per chat. `External::ModelCatalog` stays for the hostings page until PR 7 |
| `UserMessage`, `AssistantMessage`, `ToolCall`, `ToolCall::Function` | Deleted; `Message` by role, `ruby_llm_tool_calls` |
| `Provider::Openai`/`Provider::Anthropic` chat methods and parsers | Deleted; `converse` on the transports. Their config-reading parts stay until PR 7 |

- **One turn per chat.** The gem claims a run with a 60-second lease renewed every 15 seconds,
  claims each tool call before it runs, and `Chat.interrupted` finds lapsed claims. Two Retry
  requests at once are one turn, and a double-clicked approval is one decision. A job Sidekiq
  stops at its shutdown timeout lets go of its claim and is requeued, so no `:shutdown` hook is
  needed (built in 6a, tested); `ChatResumeJob` (every
  minute) resumes interrupted chats and re-enqueues chats whose last message is an unanswered
  user message with no claim.
- **Retry** is `POST chats/:id/response`: on an answered chat it returns the latest message
  without calling the model; on a failed turn it repairs it, never running a tool twice (#5711's
  rule). **Stop** is `DELETE`: `chat.cancel`, polled at most once a second; the text so far
  stays, shown as Stopped, a running tool finishes, and queued messages are withdrawn.
- **A message sent mid-turn joins the running turn** (`steer: true`), shown as a queued bubble
  that can be withdrawn.
- **Approvals.** Destructive tools (`annotate :destructive`, #5708) declare `requires_approval`;
  the chat waits on `pending_questions`, and an Approve/Deny card answers them (6c, #6574). Stop
  denies pending approvals. Until then a round's tools run one at a time, so two writes never run at
  once; 6c brings back parallel reads, with RubyLLM's `exclusive` flag on every tool that writes.
- **History.** Each Sure endpoint is its own RubyLLM provider slug, so the gem's `NativeContent`
  rule (producer = slug and model) strips one endpoint's reasoning and signatures before another
  sees them; section 5.5's drop rule needs no Sure filter. Gemini's placeholder signature is
  dropped (failover never continues another model's round). An overflow is
  `ContextLengthExceededError` and the `reply_error` "too long, start a new chat". The public
  `before_request` payload hook is the fallback if a rule needs the raw request.
- **The OpenAI Responses API** is used stateless (`store: false`, encrypted reasoning replayed).
  `previous_response_id` and `chats.latest_assistant_response_id` go: the gem doesn't chain
  (crmne/ruby_llm#1724) and Kilo's gateway refuses it. An endpoint's `responses_api` flag becomes
  its `<slug>_protocol`.
- **A reloaded chat sends the same bytes.** Each round is its own row and tool results are stored
  as sent, so #5078's prefix test holds across a reload, tool round included (spike C). Sure adds
  no key ordering of its own.
- **Tools carry the job's lane.** Tool threads inherit fiber storage, so `Fiber[:ai_capsule]` and
  the lane follow with no `SureTool` code (spike B).
- **Streaming.** `acts_as_message broadcasts: false`: each message appends and replaces its own
  partial, and `Chat#broadcast_status` redraws the status line, because the gem's page refresh
  never reaches the chat in the permanent sidebar frame. So turbo-rails isn't bumped and the
  gem's `chat-message` controller isn't used (crmne/ruby_llm#1923 stays open for apps that
  refresh). Chunk broadcasts are throttled in `respond`'s chunk block.
- **The route chooses the model.** The chat form's hidden `ai_model` field and the API's `model`
  parameter are accepted and ignored; `messages.ai_model` records the model that served the turn.
- **Storage.** `ruby_llm_models`, `ruby_llm_tool_calls` (unique per message, not globally),
  `ruby_llm_queued_messages` and `ruby_llm_usages` are created. The gem reads `ruby_llm_usages`
  to decide whose reasoning to strip, so it isn't optional; `RubyLLM::Accounting::Usage.ledger =
  nil` keeps one-off calls out of it, and `llm_usages` stays the store Sure displays.
  `Ai::ModelRegistry.sync!` fills `ruby_llm_models` from `Ai::Config` and calls
  `RubyLLM.models.load_from_store`; an empty table would otherwise get the gem's whole catalog
  copied in on the first chat.
- **What isn't used, and why.**
  - `fallbacks`: they switch model through the first endpoint's context and gate, fall back
    after chunks have streamed, and hide the switch from Sure; failover stays Sure's (5.4).
  - `ask_later` durable agents (one step per job): execution is at least once, so tools must be
    safe to run twice, which Sure's write tools aren't.
  - A loop of `step`: each step takes and releases the claim, so two jobs could both drive one
    chat; `complete` holds it for the turn.
  - The agent's own instructions convention: Sure chooses the prompt (8.3).
  - `with_compaction`: provider-side only, so it's used only where an endpoint's provider has it.

## 9. `Ai::Result` and `Ai::Error`

```ruby
Ai::Result = Data.define(:value, :error, :availability, :usage, :route, :failed_over_from, :remaining, :correlation_id) do
  def self.unavailable(availability) = new(value: nil, error: nil, availability:, usage: nil, route: nil,
                                           failed_over_from: nil, remaining: [], correlation_id: nil)
  def success?      = error.nil? && availability.nil?
  def unavailable?  = !availability.nil?
  def cancelled?    = error.is_a?(Ai::Error::Cancelled)
  def remaining_ids = remaining.map(&:id)   # items a batched call didn't reach (section 8.1)
end

module Ai::Error
  Base           = Class.new(StandardError)
  class Unavailable < Base           # call! on a feature that resolves unavailable
    attr_reader :reason              # the same reason Ai::Availability gives (section 16)
    def initialize(reason) = super("AI unavailable: #{@reason = reason}")
  end
  Cancelled      = Class.new(Base)
  Busy           = Class.new(Base)   # background job found its host's gate taken; re-enqueued, not an error
  Preempted      = Class.new(Base)   # an interactive call took the host; Generation#call resends, never raised further
  Unreachable    = Class.new(Base)   # connection refused / DNS; failover + down mark
  MarkedDown     = Class.new(Unreachable)   # every route marked down for a passing failure, nothing sent (section 5.4)
  Timeout        = Class.new(Base)   # failover + down mark
  RateLimited    = Class.new(Base)   # 429; failover + key mark, retryable
  Upstream       = Class.new(Base)   # 5xx; failover + down mark
  Unauthorized   = Class.new(Base)   # 401/403; failover + key mark, not retryable (the key is wrong)
  NoCredit       = Class.new(Base)   # the key's balance is spent; failover + key mark, not retryable
  ModelMissing   = Class.new(Base)   # the endpoint doesn't have the model (Ollama's 404); failover + model mark
  ContextTooLong = Class.new(Base)   # 400 saying the input is too long; escalation
  InvalidOutput  = Class.new(Base)   # parse / schema failure after the transport's fallbacks; escalation
  Refused        = Class.new(Base)   # any other 4xx; not retried anywhere
end
```

Transports map SDK and Faraday errors into this taxonomy, including each provider's wording for a
context-length 400. `Ai::Error` replaces `Provider::Error` and `Provider::Response`.

`NoCredit` and `ModelMissing` are configuration problems, not refusals of one request, so they
mark the key or the model rather than counting as `Refused`. A spent balance looks different on
each provider, all recorded live in the spike: Anthropic answers a 400 "credit balance is too
low" (which RubyLLM already raises as `PaymentRequiredError`), OpenAI a 429 `insufficient_quota`
(which RubyLLM retries as a rate limit, so the adapter maps it before retrying), and OpenRouter a
402. Anthropic also checks the balance before the model name, so on a spent key a health probe
can't tell a bad model name from an empty balance.
`Ai::GenerationJob` calls `call!` and uses
`retry_on Ai::Error::RateLimited, Ai::Error::Timeout, Ai::Error::Upstream, Ai::Error::Unreachable, wait: :polynomially_longer`
and `discard_on Ai::Error::Unavailable, Ai::Error::Refused, Ai::Error::Unauthorized, Ai::Error::NoCredit, Ai::Error::ModelMissing, Ai::Error::ContextTooLong, Ai::Error::InvalidOutput, Ai::Error::Cancelled`.
A job whose feature became unavailable after it was queued (chat turned off, consent withdrawn)
is discarded, and its reason is logged.
These job-level policies apply after the in-call failover or escalation (section 5.4) has
already been tried. `Ai::Error::Busy` is handled separately: the job re-enqueues itself after 5
to 15 seconds (random), with no attempt limit, because a busy host isn't a failure. Feature code
has no `rescue` blocks of its own. Health probe failure codes map from the same classes.

The plumbing doesn't promise idempotency. A retry may call the model again with the same input,
and applying a result safely more than once is the calling workflow's job (for categorization,
enrichment locks already do this).

## 10. Instrumentation: Langfuse, usage/cost, debug log

These are subscribers to one event:

```ruby
# config/initializers/ai_instrumentation.rb
ActiveSupport::Notifications.subscribe("usage.ruby_llm", Ai::Instrumentation::UsageSubscriber.new) # LlmUsage row per request, success AND failure (fixes drift bug 2)
ActiveSupport::Notifications.subscribe(/\.ai\z/, Ai::Instrumentation::LangfuseSubscriber.new)    # trace + generation; no-op when Langfuse unset
ActiveSupport::Notifications.subscribe(/\.ai\z/, Ai::Instrumentation::DebugLogSubscriber.new)    # DebugLogEntry on failure / unavailable / failover
ActiveSupport::Notifications.subscribe("compare.ai_shadow", Ai::Instrumentation::ComparisonSubscriber.new) # shadow runs only
```

- Every event carries a **correlation id** (`sync_id`, `rule_run_id`, `chat_id`, `pdf_import_id`),
  written to `llm_usages.metadata` and Langfuse. It answers "did AI run last night, and for what?".
- `llm_usages.operation` values become feature keys, so usage sums per feature. A data migration
  rewrites existing rows (in 8b: no earlier PR built it).
- The table keeps its columns: `provider` holds the endpoint's name, `model` the model's name,
  and `estimated_cost` the provider's reported cost when it gives one, otherwise the cost from
  the model's prices. Since #4549 (v0.7.6), an OpenRouter call records OpenRouter's own
  `usage.cost` in US dollars; RubyLLM's `:openrouter` provider reads the same field as
  `tokens.reported_cost`, and adds a BYOK key's upstream cost, which #4549 doesn't, so the
  adapter takes it from there. The usage recorders go in PR 2e; `Provider::Openai::UsageCost`,
  which chat's usage rows still use, goes with chat in PR 6. `metadata` gains `route` (endpoint,
  model, overrides, prompt), `error_class`, `failed_over_from` and `escalated_from`, which the
  health page's rates read (section 13).
- Transports normalise usage once into
  `Ai::Tokens = Data.define(:input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens, :cost)`,
  named after `RubyLLM::Tokens`, which holds the same counts. v0.7.6 added a top-level `Usage`
  (installation telemetry, #4295) beside `LlmUsage` (the table), so a third `Usage` would read
  ambiguously (call by @josh-sanders during development of PR #4440).
  Cost is the provider's reported cost, otherwise the model's prices, so `LlmUsage.calculate_cost`
  and `.infer_provider` go away.
- Agent calls report no tokens. They're still recorded, with zero cost, so the usage page shows
  that they happened.
- Cancelled calls are recorded too, because a request that isn't streamed still costs money.
- Secret redaction lives in one helper that every subscriber uses. What Langfuse traces contain
  doesn't change.
- **Cached tokens.** RubyLLM's `input_tokens` excludes cached tokens, unlike the raw APIs: the
  spike's 34-tool list showed as 512 input tokens where the prompt was 12,457. `Ai::Tokens` keeps
  both, and the prompt size is `input_tokens + cache_read_tokens`.
- **RubyLLM's usage ledger: kept, and created in PR 6** (call by @josh-sanders during
  development of PR #4440, option (a) — the "double-write and move on" option from the
  ledger discussion). A persisted chat writes one `ruby_llm_usages` row per provider
  attempt — an unguarded `ruby_llm_usages.create!` inside a savepoint, with only a
  rescue → `RubyLLM.logger.warn` — in both 2.1.1 and 2.2.0. With the table absent, every
  chat attempt logs a warn line, on the busiest AI path an install has; with it present,
  attempts persist with no Sure code. So PR 6 creates the table alongside the claim columns.
  Sure never reads it: `llm_usages` remains the usage store — per-request rows grouped per
  call by `call_id`, feature keys, routes, error classes, correlation ids. The 2.2 ledger is
  no substitute: it still carries no feature, route, correlation id or error class,
  `operation` is limited to the gem's twelve, `provider` is RubyLLM's slug (`openai` for
  llama.cpp), and local models have no price. No backfill, no display, and Sure pays one
  INSERT in a savepoint per attempt — the price of not fighting framework internals on the
  very path PR 6 rebuilds (spike: "the usage ledger writes rows for each attempt").
  Sure does depend on it, though: RubyLLM's `NativeContent` reads each message's usage rows to
  decide whose reasoning and signatures to strip, so it isn't only a log. PR 6 replaces 2a's
  "never create `ruby_llm_usages`" rule, owns the rows by the family, and keeps generations off
  it if `Usage.ledger = nil` allows ([`pr-6-chat.md`](pr-6-chat.md)).
- **A row per request, shown per call** (call by @josh-sanders during development of PR #4440). An `.ai` event wraps a whole call, so
  RubyLLM's retries and the `auto` chain's resends inside it would go uncounted: in the spike,
  four requests were one event with the last one's tokens, and an answer the chain rejects as
  mostly null is billed all the same. So `UsageSubscriber` writes one `llm_usages` row for each
  `usage.ruby_llm` event, which RubyLLM publishes for every request, with its status (succeeded,
  failed, cancelled) and tokens. The subscriber runs in the caller, so it reads Sure's call
  context, which the transport sets around each call: the feature, the route, the correlation id
  and a new `call_id` (spike: the subscriber saw the correlation id). `llm_usages` gains
  `call_id` (uuid, indexed, nullable) and `status`; existing rows, and the rows today's chat and Jev
  write through their old recorders until PR 6 and PR 2d, have a null `call_id` and count as
  one-request calls.
  - **The usage page looks as it does today:** one row per call, grouped by `call_id`, with its
    requests' tokens and cost summed, and the statistics count calls. Clicking a call opens its
    requests: status, tokens, cost and error, so a reader sees how the call was summed.
  - The `.ai` event still carries the call's summed `Ai::Tokens`, for Langfuse and the debug log.
  - A request the gate interrupts comes through as `failed`, so the health page's failure rates
    leave out `Preempted`.
- **Two tracing modes, never at once, both in PR 2a** (call by @josh-sanders during development of PR #4440). `content` (the default) sends Sure's `.ai` events to
  Langfuse with prompts and outputs. `metadata` sends RubyLLM's own OpenTelemetry spans to any
  OTLP backend: model, settings, finish reason, tokens and latency, with no prompts, tool results
  or answers. It loses the route and prompt key, Sure's error class, and errors raised before
  RubyLLM is called. An operator who wants cost and latency without sending financial data out
  picks `metadata`.

## 11. `Ai::Sequencer` — interactive work first

The sequencer decides when a job's LLM request reaches the server. It has three lanes, a chat
capsule, and one gate per local host that lets chat interrupt background work. This section was rewritten after the RubyLLM spike's job-runner runs
([`rubyllm-spike-report.md`](rubyllm-spike-report.md), "Job runners and chat priority"); the
choices it makes are product decisions with the evidence in the report's decisions register.

**Opt-in** (call by @josh-sanders, agreed by @luis-ibanez, 2026-12-03, from the reviews of #5756,
#5758 and #5784). Chat first is one install setting, off by default. It was designed for a
household running a local model. On an instance many families and users share, strict lane
order starved background work, and the typing hold let one user keep a shared host from every
other family. With the setting off there is no gate: the AI queues take turns and a local
server queues requests itself, as on `main`. With it on, everything below applies, in one worker
process. [`pr-4-sequencer.md`](pr-4-sequencer.md) lists the planned fixes.

**The target.** A chat waits about 2 s, and never more than 5 s, for background work on a local
host (call by @josh-sanders during development of PR #4440). The time the model takes to read the chat's own context isn't counted: on a CPU it's tens
of seconds (48.7 s for 3.3k tokens on the spike's server) whatever the plumbing does.

**What the spike measured** (qwen3.6 on llama.cpp, CPU only, one run each). Merchant detection
was queued, then a chat turn with 3.3k tokens of context arrived while a merchant call was running:

| What happens when chat finds the host busy | Chat's extra wait | Chat's first word | Chat done | Server |
|---|---|---|---|---|
| Nothing; chat alone | — | 48.7 s | 69.7 s | 1 slot, MTP |
| Every call sent at once; llama-server queues them | 325 s | 369 s | 396 s | 4 slots, no MTP |
| Chat goes next, 25 transactions per call | 45 s (up to 72 s) | 94 s | 112 s | 1 slot, MTP |
| Chat goes next, 5 transactions per call | 8 s (up to 15 s) | 58 s | 71 s | 1 slot, MTP |
| One of four slots kept for chat | ~0 s | 48 s | 103 s | 4 slots, no MTP, 16k context each |
| **Chat interrupts the running call (Sidekiq threads)** | **0.09 s** | **48 s** | **69 s** | **1 slot, MTP, 64k context** |

Only interrupting and a kept slot meet the target. A kept slot needs `--parallel` of 2 or more,
which on llama.cpp turns off MTP speculative decoding and, unless `--kv-unified` is set, splits
the context between the slots; the chat then shares the CPU and finishes 30 s later. So the gate
interrupts, and a server run with several slots is the operator's choice for throughput, not
something Sure asks for.

**Three lanes, three queues, two capsules.** Each feature's lane is fixed in the routing table, so
adding a feature never adds a queue.

| Lane | Queue | Capsule | Features |
|---|---|---|---|
| Interactive | `ai_interactive` | `ai_chat`, `RAILS_AI_MAX_THREADS` threads | `chat`, `bill_setup`, `search_documents` |
| Prompt | `ai_prompt` | `ai`, in turns with background | `extract_pdf`, `embed` |
| Background | `ai_background` | `ai`, in turns with prompt | `categorize`, `shadow_categorize`, `detect_merchants`, `enhance_merchants`, and probes |

They replace `ai_high_priority` and `ai_low_priority`. For one release the `ai` capsule also
drains the old queues.

**Prompt and background take turns by default** (call by @josh-sanders, 2026-12-03, after
@luis-ibanez's test on #5756: in strict order, 152 prompt jobs ran and no background job while
`ai_prompt` stayed busy). The `ai` capsule's queues all weigh 1, so Sidekiq picks among them at
random on each fetch, as PDF reading and categorization took turns in `ai_low_priority` on
`main`. Strict lane order, with prompt before background, is an install setting
(`Setting.ai_prompt_before_background`, off by default; `Ai::LaneFetch` reorders the queues on
each fetch) for an install with few families, few concurrent users and a local model on home
hardware. Rule 1 below orders callers waiting at a local host's gate; this setting orders the
jobs a free AI thread takes next. The old AI job classes stay for one release as shims that hand their work to the new jobs
(#5769), and go in the release after.

A job's lane comes from its queue (`ApplicationJob#run_in_ai_capsule` reads
`Ai::Routes.lane_for_queue`), not from its feature's plan. Each job picks its queue with
`Ai::Routes.queue_for(feature)`, and a test fails when a job that does so isn't checked against
the lane its feature declares in `Ai::Routes` (decided in the #5077 close-out, 2026-12-18).

- **Chat has its own threads.** In the spike, one `ai` capsule of four threads took four merchant
  jobs (three at the server, one waiting for the host), and the chat job sat in Sidekiq's queue
  for 136 s until a thread came free: strict queue order only decides what a free thread takes
  next. A one-thread `ai_chat` capsule gave chat its first word as fast as a fiber worker did
  (48.3 s against 48.2 s).
- **Thread counts.** `config/sidekiq.yml` keeps its sizing for the default capsule
  (`RAILS_MAX_THREADS - RAILS_AI_MAX_THREADS`) and the `ai` capsule (`RAILS_AI_MAX_THREADS`,
  default 1). The `ai_chat` capsule has as many again (call by @josh-sanders, 2026-11-25; one
  thread before), which come on top and aren't counted in the database pool:
  Rails 8.1 returns a connection after each query outside a transaction, and in the spike a pool
  of 3 served 200 threads making AI calls. The exception is a transaction held across an AI call,
  which keeps its connection; the plumbing never opens one around a call. @luis-ibanez's review on #5756
  forced a `ConnectionTimeoutError` by holding connections in a test, which ends a run as failed;
  no real job was shown to hold one that long, so the pool stays as it is (call by
  @josh-sanders, 2026-12-03).
- **Cloud parallelism comes from `RAILS_AI_MAX_THREADS`.** Cloud endpoints have no gate, so their
  calls run as many at once as there are AI threads; RubyLLM retries 429s with backoff. In the
  spike 200 threads and 200 fibers made 200 cloud calls in the same time (3.1 s and 3.0 s) with
  the same memory, so Sure stays on Sidekiq. A fiber worker (Solid Queue, `fibers: N`) would
  remove this setting and the chat capsule, at the cost of a second job runner, fiber isolation
  for the whole app, and a stalled worker whenever one job blocks (a `vips` render stalled the
  others for 0.28 of its 0.33 s).

**One gate per local host, in each request.** The gate lives inside RubyLLM: every HTTP request a
RubyLLM context makes, streamed or not and with its retries, runs inside
`instrument("request.ruby_llm")` on the context's `instrumenter`, a public setting. For a local
endpoint the transport sets an instrumenter that holds the host's gate for that block, in the
lane of the job making the call. Jobs, generations and transports don't change where they call;
embeddings, probes, Jev and a chat tool's nested call all pass through it. Until chat moves
(PR 6), today's chat holds the gate itself around each provider request (section 19, PR 4).

- **Keyed by host.** The key is the endpoint's host, without port, path or scheme. A chat server
  on `http://llm.lan:8080` and an embedding server on `http://llm.lan:8081` usually share a CPU or
  GPU and don't know about each other, so they share one gate; chat goes first. The cost: two
  GPUs in one machine on different ports are serialised too; to run them side by side, give the
  endpoints different host names.
- **Sized from the server.** The gate admits as many requests as the host has parallel slots, so
  Sure never sends more than the server can run and llama-server's own queue, which answers in
  arrival order and can't be reordered, stays empty. For llama.cpp the health probe reads
  `total_slots` from `/props`; for other local servers it's the endpoint's `parallel_requests`
  (the field the Jev transport already has), default 1. With two or more slots, one is kept for
  the interactive lane. Servers on one host's ports share its GPU, so the gate has as many places as
  the smallest of them has slots (call by @josh-sanders, 2026-12-03).
- **Cloud endpoints have no gate.**

**Rule 1: callers wait in lane order.** Interactive first, then prompt, then background, each in
order of arrival. A waiting interactive call has no timeout of its own: the chat watchdog
(`Setting.ai_response_timeout`) already ends a turn that waits too long, and cancelling it removes
the waiter.

**Rule 2: an interactive call interrupts.** An interactive call that finds its host full
interrupts the running call of the lowest lane, background before prompt. Interactive calls never
interrupt each other.

- **The interrupt closes the call's connection** (call by @josh-sanders during development of PR #4440). On a local host, prompt and
  background calls are streamed, and the gate closes the running call's HTTP connection; the
  call then raises `Ai::Error::Preempted`. llama-server stops a request whose connection closes,
  including one still reading its prompt, which no chunk-based check can reach because no chunk
  arrives until the read ends. In the spike (spike: "Prompt cache and prompt reads on one slot"),
  a chat sent 10 s into an 11,575-token prompt read waited about 209 s with the read left
  running, and about 20 s with its connection closed: llama.cpp stops between prompt batches
  (2,048 tokens by default, about 35 s on that CPU). A merchant call's whole read took about
  8.5 s, and a call already writing stopped at once (the chat started 0.09 s after the
  interrupt). Closing the connection through RubyLLM and Faraday from the gate's thread is the
  part to build and test in PR 4; the spike closed `Net::HTTP` directly.
- `Preempted` never leaves `Ai::Generation#call`: the generation waits for the gate again, now
  behind the interactive call, and sends the same request. It isn't a failure, isn't counted as
  an attempt, and doesn't mark the endpoint down or move to the next route.
- **What it costs.** The interrupted request's work is lost: at most one call, and on a slow
  server one call can be minutes. Local routes therefore use smaller batches: on the spike's
  server, merchant detection ran at 20.8 transactions a minute at 25 per call and 19.6 at 5 per
  call, while one call went from 72 s to 15 s. The `llama_cpp` preset's models already default to
  `batch_size: 10` (29 s a call there), against today's `LLM_MAX_ITEMS_PER_CALL` default of 25.
- **What it can't do.** A prompt read stops only at the end of its current batch, so a chat sent
  during a long read (a PDF statement) can still wait up to one batch. #4444's typing hold covers
  that case (below). Embedding requests aren't streamed and can't be interrupted; they're short
  (the longest wait behind one in the spike was 0.17 s).
- **The gate is held per request, not per chat turn** (call by @josh-sanders during development of PR #4440). A background call may run
  between a chat's rounds. On one slot, today's llama.cpp keeps the chat's evicted prompt and
  restores it: across a merchant call and an 11,575-token statement between rounds, round 2 still
  read only 40 tokens and served 2,640 from cache (first word in 0.9–1.0 s). That removes the
  reason #4237 ran a turn's calls back to back. Ollama, LM Studio and older llama.cpp builds
  weren't tested; an issue can bring a turn hold back for them.
- **#4444's typing hold stays, in the gate** (call by @josh-sanders during development of PR #4440). While someone types in the chat box
  (its existing Stimulus controller and `POST /chat_reservation`), new background and prompt calls
  on the local host that chat's route uses don't start: they re-enqueue as under Rule 3. The hold lasts
  60 seconds from the last keystroke, with #4444's 15-minute cap and its "ready" and "busy" bubble.
  So a long prompt read rarely starts just before a chat is sent. #4444's 60-second hold after
  each reply goes: spike A shows the follow-up keeps its cache anyway. An external assistant's own
  calls pass no gate, so typing to it, and its whole turn, hold new background calls off every local
  host (call by @josh-sanders, 2026-11-25).

**Rule 3: background jobs never wait.** If a background call finds its host's gate taken, the
gate raises `Ai::Error::Busy`, and the job re-enqueues itself after 5 to 15 seconds (random) and
frees its thread, so background work waiting on a local host can't hold every AI thread while
cloud-routed jobs wait. Prompt calls wait in lane order.

```ruby
# app/models/ai/sequencer.rb
module Ai::Sequencer
  # Runs the block with the first route in the plan that isn't down, in the plan's lane. A busy
  # host never sends the call to a later route: the gate inside the transport waits, interrupts
  # or raises Busy (rules 1-3).
  def self.run(plan)
    route = plan.routes.find { !Ai::Router.down?(_1) } or raise Ai::Error::Unreachable
    with_lane(plan.lane) { yield route }
  end

  # The host's gate in this process, or nil for a cloud endpoint.
  def self.gate_for(endpoint) = endpoint.local? ? gates.for(endpoint) : nil
end

# app/models/ai/transport/gate_instrumenter.rb: RubyLLM's config.instrumenter for local endpoints
class Ai::Transport::GateInstrumenter
  def instrument(name, payload = {}, &block)
    return @delegate.instrument(name, payload, &block) unless name == "request.ruby_llm" && block

    @gate.hold(Ai::Sequencer.lane, interrupt: Ai::Sequencer.interrupt) { @delegate.instrument(name, payload, &block) }
  end
end
```

**Between a chat's tool rounds the host is free.** The gate is held per request, not per turn, so
while a chat's tools run, a waiting background call can start; the chat's next round interrupts
it. For the same reason a tool's own AI call (`search_family_files` embedding its query) can't
deadlock on the turn that called it.

**Small batches.** `Ai::GenerationJob` runs one batch and enqueues the remainder at the back of
its queue, so families' batches interleave and one family's large import takes turns with other
families' work (call by @josh-sanders during development of PR #4440). One code path serves both kinds of install, which generally split
by where the model runs:

- **Local models, usually one family.** Re-enqueueing changes little, since chat has its own
  capsule and gate. Small batches pay off: an interrupt loses one batch, and cancelling stops
  sooner. The local presets set `batch_size: 10`.
- **Cloud models, usually many families.** Re-enqueueing is what gives fairness: a big import
  can't hold an AI thread until it's done, and its requests spread over the shared key's rate
  limit (M3). Nothing interrupts a cloud call, and every call resends the instructions and the
  category list, so smaller batches would only cost more. The cloud presets keep today's
  `batch_size: 25` (`LLM_MAX_ITEMS_PER_CALL`).

A home lab shared by several families is served the same way: the families take turns, and the
gate keeps chat first.

**One worker per local host.** Gates live in each process, so two workers would each admit a
host's full size: in the spike two workers, each keeping one of four places for chat, let six
merchant calls through to a four-slot server, and the chat queued inside llama-server behind them
(200 s to its first word). An install that runs several workers against one local host runs the
AI capsules on one of them: `RAILS_AI_MAX_THREADS=0` on the others leaves both AI capsules out.
The health page shows the AI threads per worker (from `Sidekiq::ProcessSet`) and warns when two
workers serve the same local host. A shared gate across processes (Solid Queue's
`limits_concurrency` held across two workers in the spike; a Redis semaphore wasn't tested) is
future work if one worker isn't enough.

**No LLM call on a web thread.** Smart-fill and smart-configure render a skeleton, enqueue a job
on `ai_interactive`, and receive the result as a Turbo Stream broadcast, the same pattern as
`Chat#broadcast_pending_status` (call by @josh-sanders during development of PR #4440). Their author built them synchronous on purpose
("one small LLM call … slow local models may want a generous request timeout", #3202). The job
keeps what they set out to do: the same dialog, the same bounded charge history, and nothing
applied until the user checks it. It changes only the delivery, because a call on the web thread
holds a Puma thread, can't take the gate that puts chat first (drift bug 7), and on a slow local
model can outlast a reverse proxy's timeout. Non-PDF embedding in `ImportsController` (#961) and
health probes become jobs too.

**Visible waiting.** Each gate records its holders, waiters and interruptions in `Rails.cache`
(`ai/gates/<host>`: worker, job id, feature, lane, since). The chat watchdog
(`Chat.response_timeout`) and `BackgroundJobHealth` read it, so the UI can say "waiting for the
model; 1 task ahead" instead of timing out silently, and the health page shows the same data.

The sequencer moves #4444's typing hold into the gate (Rule 2) and replaces its Sidekiq fetch class.

**#4237's health signals carry over** (call by @josh-sanders during development of PR #4440),
adjusted to the new queues: the lane queues and the chat capsule's queue don't count towards
`SidekiqHealth`'s "queue backed up" (a large run queues for hours, and Rule 3's re-enqueues would
look like churn); `ai_queues_not_polled` covers every AI queue, which matters most during the
upgrade, when a worker started with the old queue names would leave chats unanswered; and the
chat's busy bubble shows the gate's "waiting for the model; 1 task ahead".

## 12. Cancellation

Users can cancel AI work they started: a chat response, a smart-configure or smart-fill request,
and a PDF import.

- The record that started the work holds the status, so the plumbing takes a `cancelled:`
  callable, for example `-> { pdf_import.reload.cancelled? }`. There's no separate token to
  expire. Today none of these records can say "cancelled", so PR 3 adds it (3b; chat's in PR 6):

  | Work | Record | Change |
  |---|---|---|
  | Chat response | The assistant `Message` | RubyLLM's own: `chats.cancelled` and the kept reply's `Message#cancelled?` (PR 6 drops `messages.status`; [`pr-6-chat.md`](pr-6-chat.md)) |
  | PDF import | `PdfImport` | `cancelled` added to `Import`'s `status` enum (a string column, no migration) |
  | Smart-fill, smart-configure | `RecurringTransaction::Suggestion`, new | A table: `recurring_transaction_id`, `family_id`, `mode` (`fill` or `configure`), `status` (`pending`, `complete`, `failed`, `cancelled`), `result` (jsonb). The controller creates one and enqueues the job; it's the `bill_setup` requester, and its `apply_ai` stores the result and broadcasts it, so a reload still shows it |

  Each requester's `ai_cancelled?` reads its own status.
- **Cooperative, as #2685's cancellation is: nothing is killed mid-write** (call by @josh-sanders during development of PR #4440). The
  plumbing checks it before a request passes the host's gate, between batches, and on every
  streamed chunk (PR 4 checks once a request has its place; 3b sets how often a streamed chunk
  checks). A cancelled conversation stops reading the stream and closes the connection. A request
  that isn't streamed can't be aborted once sent, so its result is discarded when it returns and
  its usage is still recorded. The UI says "Stopped. The model may still finish this request."
- **In chat**, which has no stop today: stopping a streamed answer closes it at once (llama.cpp
  stops generating when the client goes, so the host is free; a cloud provider bills only what it
  produced), and the text so far stays on the message, marked "Stopped". A tool already running
  finishes honestly and its result is kept; the turn ends before the next model round. A turn
  waiting for approval ends without running the tool. The chat's claim is released, so the next
  message can start. A person's stop is never sent again, unlike the gate's interrupt (section 11).
- A cancelled call returns `Ai::Result` with `Ai::Error::Cancelled`, which jobs discard.
- Cancelling is a `DELETE` on the resource that started the work (section 15).

## 13. Health checks

- **Probes run per model**, for every model that appears in any route. `Ai::ProbeJob` runs on
  `ai_background` through `route.transport.probe(model)`, so a probe exercises the same client,
  headers, timeout and proxy as production. It checks the declared capabilities: tool calling,
  structured output, vision, documents (a PDF accepted as a file), OCR, embedding and judging.
- `AiHealth::Probe` keeps its caching, redaction, debug logging and `confirming_tools_refusal`
  logic, but stops building its own clients (call by @josh-sanders during development of PR #4440). #3155's 60-second cache, "Run checks
  again" and "opening a tab triggers no AI request" stay; only the probe itself moves into a job,
  whose result arrives by Turbo Stream.
- **A probe compares the model's name.** LM Studio answers a request for a model it doesn't have
  with whichever model is loaded, and a 200, so a probe that checks only the status passes the
  wrong model.
- **Probes use the endpoint's timeout.** A separate short probe timeout made sense while probes
  blocked a web thread. As jobs they use `timeout_seconds` like production calls, so a slow local
  server (a CPU host loading a model, at 300 seconds) isn't marked down by a probe that gave up
  after 5.
- **Probes queue like other background work.** On a busy local host a probe re-enqueues
  (Rule 3), so that host's result can be minutes old while it serves chat. The page shows each
  result's age. Results are kept 24 hours and look stale after 5 minutes; #3155's 60 seconds
  becomes the shortest gap between two checks of one model, because with a job per model the first
  results would expire before the last check ends (call by @josh-sanders, 2026-12-16).
- **The health page** (`settings/ai/health`) shows, per endpoint and model: up or down, latency,
  declared and confirmed capabilities, and any down mark. Per model and feature, it shows the
  invalid-output rate and how often calls escalated past it ("qwen3-3b: 30% escalated for
  categorize"), so an admin can reorder the route list; nothing marks a model as weak
  automatically. Both rates come from `llm_usages`: the usage subscriber writes `error_class`,
  `failed_over_from` and `escalated_from` into `metadata` on every call (section 10). Where shadow runs exist, it also shows agreement by confidence band from
  `Ai::Comparison`, which tells an admin whether a model's confidence can be trusted
  (`calibrated_confidence`, section 6).
- **Operations on the same page:** lane state (queue depths, each local host's gate size, the
  jobs holding it and waiting for it, and its interruptions), a warning when two workers serve
  the same local host (section 11), the AI threads per worker so an operator can see how many calls
  can run at once (section 11), where the config came from (UI, `AI_CONFIG` or the deprecated ENV)
  with a warning when workers loaded different digests. "Re-probe" enqueues probe jobs; the web
  never calls a model.
- **Context window check.** Presets for servers that report their context name it with a
  `context_probe:` field. The probe reads the server's figure, and the health page warns when a
  model's `context_window` is larger ("qwen3-8b declares 32768, the server runs 8192"), because
  batches sized for the declared window would be truncated. Nothing is changed automatically.
  - `llama_cpp_props`: `GET /props`, `default_generation_settings.n_ctx`, the context of one slot
    (the server's total divided by its parallel slots, unless it runs with `--kv-unified`), which
    is what one request gets. The same call's `total_slots` sizes the host's gate (section 11).
  - `ollama_show`: `POST /api/show`, `model_info["<architecture>.context_length"]`, the model's
    maximum. Ollama doesn't report the context it actually loads, so this check only catches a
    declared window above the model's maximum.
- **Copy diagnostics.** A button on the health page copies a redacted text block for bug reports:
  Sure version, config source and digest, each endpoint's preset, protocol and location, its
  models with declared and confirmed capabilities, the routes, down marks, lane state, AI threads
  per worker, and the last error class and time per feature. Keys, headers, agent settings,
  family names, prompts and transaction text are never included, and local host names are
  replaced by labels (`local-1`, `local-2`). It's built in the web from stored data, with no
  model call.
- **The AI-cache reset stops.** Changing a model no longer clears every family's AI cache.
  AI-set values stay until AI locks are redesigned.

## 14. MCP's AI tools and Pipelock

**The MCP server itself is a separate proposal**: its renames, a tool catalog shared with chat,
`read_only?` and scopes, and a family switch. This section covers only what the AI plumbing needs
from it. MCP keeps working as today throughout, `mcp_only` families included: today's MCP never
reads `assistant_type`.

**AI-dependent tools run through the AI pipeline.** Two MCP tools call AI:
`import_bank_statement` (`extract_pdf`) and `search_family_files` (`search_documents`: pgvector and
Qdrant embed the query, and the OpenAI adapter calls the vector store's search). Both make that
call inside the MCP web request today. `McpController` counts each permitted tool call
(`Usage.capture("mcp_call_served_daily")`, #4295) before running it; that stays in the controller,
before a tool is run or handed to `Ai::ToolJob`. Their AI work moves into the `ai` capsule like every other
AI call, in 3c, with the other web-thread calls (section 19).

- An AI-dependent tool is listed only when `Ai.available?(feature)` is true for the token's user,
  so a client never sees a tool that can't work by setup. This replaces today's check in PR 2.
  `search_family_files` is the exception, because #3422 makes it useful without AI: it's always
  listed, searches full text only when `search_documents` is available, and otherwise falls back
  to #3422's metadata search over the vault, saying why (the router's reason, such as
  `:not_configured` or `:no_family_consent`), never "no documents have been uploaded". This
  keeps #3422's MCP-only case working: no AI configured, and the vault still searchable.
- **With read-only MCP tokens (#4628).** Two separate questions, two separate attributes on each
  `Assistant::Function` (suggested on #3580 and #4628):
  - **Does it write?** `search_family_files` doesn't, so it's `read_only?`;
    `import_bank_statement` creates an import, so it needs `mcp:read_write`. This attribute also
    drives `readOnlyHint`/`destructiveHint` and chat's `requires_approval` (section 8.4).
  - **What data does it expose?** `search_family_files` and `get_document_text` expose uploaded
    documents. Whether a token may see documents is a scope decision checked against the token,
    beside the user's own access (`FamilyDocument.readable_by`), not a reason to mark either tool
    as writing. #3580 currently keeps `search_family_files` from `read` tokens with
    `read_only? = false`; that's under discussion there.

  #4628 intersects a token's scope with the user's role, preview gates and tool settings in both
  `tools/list` and `tools/call`, and the data attribute is one more term in that intersection, as
  is `Ai.available?`. A search spends the operator's AI tokens like any other call. A call that AI can't serve
  answers with the router's reason, never with `403 insufficient_scope`, so a client can tell
  "AI isn't set up" from "this token can't write".
- **Only the model call moves** (call by @josh-sanders during development of PR #4440). Both tools run
  their AI work as an `Ai::ToolJob` and the MCP request waits for the result: `search_family_files`
  on `ai_interactive` for up to 30 seconds, then "busy, try again"; `import_bank_statement` on
  `ai_prompt` for up to 120 seconds, then "still extracting; call again" (calls by @josh-sanders,
  2026-11-13). The web thread waits, as it does today, but never calls a model, so the work takes the
  gate and the capsule-only check can land. The handoff is Sidekiq's Redis (`Ai::SharedState`),
  not `Rails.cache`, which isn't shared between processes on every install: the job writes its
  result to `ai/tool_results/<job id>` (expiring after 2 minutes), and the request polls that key
  every 250 ms. `ActiveSupport::Notifications` can't be used, because it doesn't cross processes.
  Chat keeps calling `import_bank_statement` inside the chat job, as today.
- **One change an MCP client sees: `import_bank_statement` becomes idempotent per `PdfImport`**
  (call by @josh-sanders, 2026-11-13). Otherwise a job that finishes after its request gave up
  still creates a `TransactionImport`, and a retry creates a second. A repeated call returns the
  existing import with `already_imported: true` (`imports.source_import_id`, unique), and a
  retry while the job runs waits for that job. Details in
  [`pr-3-off-the-web-thread.md`](pr-3-off-the-web-thread.md), step 6.
- **To the MCP work-pack:** an asynchronous `import_bank_statement` that returns a pending import,
  a read-only `get_import_status`, and streaming for long tool calls (Streamable HTTP or SSE, the
  future work #1051 listed and #2631 didn't build). They change the MCP interface, beside #4283's
  `mcp` scope.

**Pipelock.** The CI scan stays as it is. At runtime, `Ai::Transport::Http` is the only place that
builds AI HTTP clients, so it's the only place that has to honour the proxy (section 7). The proxy
change can cause new blocks on hand-built Pipelock setups that relied on Anthropic going direct;
the AI compose example (`compose.example.ai.yml`) and the Helm chart already set both proxy
variables; `compose.example.yml` sets neither.

## 15. Controllers (RESTful, thin)

AI settings move out of the 514-line `Settings::HostingsController` into one resource per
concern, under `/settings/ai`:

```ruby
# config/routes.rb
namespace :settings do
  namespace :ai do
    # family-scoped: family admins
    resource  :features,        only: %i[show update]       # the AI features page: chat mode, each feature on/off with its manifest;
                                                            # and a switch per member
    resource  :keys,            only: %i[show update]       # spending, the family's own key per cloud endpoint, and its models (7c)
    resources :family_routes,   only: %i[index update], param: :feature   # the family's customised routes, Off, reset (7c)
    resource  :categorization,  only: %i[show update]       # the categorization workflow: confidence threshold
    resource  :prompts,         only: %i[show update]       # was settings/ai_prompts; linked as "Advanced" from the AI features page
    resource  :usage,           only: :show                 # was settings/llm_usage

    # instance-wide: User#manages_instance_settings?; read-only unless the config source is the UI
    resources :endpoints do                                 # new = pick a preset
      resources :models, except: %i[index show]
    end
    resources :routes,      only: %i[index update], param: :feature   # ordered model list per feature, and shadow rates
    resources :families,    only: %i[index update]          # each family's spend on the operator's keys, and its limit (7c)
    resource  :documents,   only: %i[show update]           # the embed route and the vector store (7b); thresholds and the re-index confirm (7e)
    resource  :health,      only: %i[show create]           # create = enqueue probes
  end
end

# cancellation: DELETE on the resource that started the work
resources :chats do
  resource :response, only: :destroy, module: :chats
end
resource :smart_configuration, only: %i[show create destroy], module: :bills
resources :pdf_imports do
  resource :ai_processing, only: :destroy, module: :pdf_imports
end
```

```ruby
class Settings::Ai::BaseController < ApplicationController
  layout "settings"
  before_action :require_admin!

  # Instance-wide resources opt in. Writes are refused while a config file or the deprecated ENV
  # owns the configuration (section 4.1); the web learns that from the stored source.
  def self.instance_wide
    before_action -> { redirect_to settings_ai_features_path, alert: t("settings.ai.not_authorized") unless Current.user.manages_instance_settings? }
    before_action -> { head :forbidden unless Ai::Config.current.source == :ui }, only: %i[create update destroy]
  end
end

class Settings::Ai::EndpointsController < Settings::Ai::BaseController
  instance_wide

  def create
    @endpoint = AiEndpoint.from_preset(params[:preset], endpoint_params)
    if @endpoint.save
      redirect_to settings_ai_endpoint_path(@endpoint), notice: t(".success")
    else
      render :new, status: :unprocessable_entity
    end
  end
end
```

The validation that's inline in `HostingsController#update` today moves into the models' own
validations. The `"********"` masked-secret convention stays for `api_key`. Old routes redirect
to the new ones for one release.

Feature controllers get one AI guard, and it answers only "is this AI feature available?":

```ruby
# app/controllers/concerns/ai_feature_guard.rb
module AiFeatureGuard
  extend ActiveSupport::Concern

  class_methods do
    def requires_ai(feature, **options)
      before_action(**options) { require_ai!(feature) }
    end
  end

  private
    def require_ai!(feature)
      availability = Ai.availability(feature, family: Current.family, user: Current.user)
      return if availability.available?

      respond_to do |format|
        format.html { redirect_back_or_to root_path, alert: availability.message_for(Current.user) }
        format.json { render json: { error: "ai_unavailable", reason: availability.reason }, status: :forbidden }
      end
    end
end

class Bills::SmartConfigurationsController < ApplicationController
  include AiFeatureGuard, RecurringFeatureGuardable
  requires_ai :bill_setup
  def show    # dialog shell + turbo-stream target; result and serving model arrive by broadcast
  def create  # creates a RecurringTransaction::Suggestion and enqueues its Ai::GenerationJob(:bill_setup)
  def destroy # marks the suggestion cancelled
end
```

`ChatsController`, `MessagesController`, `Api::V1::{Chats,Messages}Controller`, `InsightsController`
("Dig in with AI"), `Bills::AiReviewsController` and `FamilyMerchantsController` all switch to
`requires_ai`. "Dig in with AI" and the bills AI review use `requires_ai :chat`.

- **Separate guards, one concern each.** `requires_ai` replaces `RequiresAiConsent`,
  `bills_one_shot_ai_available?`, the `User#ai_enabled?` checks in controllers and
  `Api::V1::BaseController#require_ai_enabled`. Domain gates stay with their domain and run first:
  `ensure_recurring_enabled` stays in `RecurringFeatureGuardable`, so when bills are off the AI
  question doesn't arise.
- **Preview features and the guest role aren't controller guards.** They filter tools, not
  access, so they stay in `Assistant.function_classes`, as today. A guest can still chat, without
  the family-config tools.
- **The JSON response** keeps the status the mobile app gets today from `require_ai_enabled` and
  adds a `reason` field, which doesn't break the app.

## 16. Working without AI

- The router always returns an `Availability` with a reason: `:not_configured`,
  `:capability_missing`, `:no_family_consent`, `:consent_outdated`
  (the feature now sends more than the family agreed to), `:user_disabled`, `:blocked_by_admin`
  (a family admin turned AI off for this member) or `:cost_cap_reached` (a
  spending limit is reached: the endpoint's, the operator's for the family, or the family's own;
  its `detail` names which and the reset day). `:no_family_consent` and `:consent_outdated`
  first appear with PR 7; `:cost_cap_reached` with 7b;
  `:blocked_by_admin` with the member switch (7d). Consent is per feature, so one feature can be unavailable while another works.
- One view component, `Ai::AffordanceComponent.new(feature:)`, renders the AI button when the
  feature is available. Otherwise it renders nothing, or a quiet hint shown only to someone who
  can act on it: "Turn on AI in your preferences" for the user, or "Turn on <feature> on the
  AI features page" for a family admin. Views stop writing `if @llm_available`.
- Features degrade instead of disappearing because domain models own the fallback (Bayes before AI
  for categorization). The AI layer doesn't know these fallbacks exist. Another is
  `search_family_files`' metadata search over the vault (#3422) when `search_documents` isn't
  available (section 14).
- **System test `NoAiSmokeTest`** (8a): with no AI endpoints, visit dashboard, transactions, bills,
  merchants, rules, insights, imports and settings, and assert there are no AI affordances, no
  errors and no `DebugLogEntry` rows of level `error`. The MCP server still answers.

## 17. Invariants as executable checks

Agents fix failing checks reliably, so each rule here is a test or a cop rather than prose.

**Custom RuboCop cops** (`lib/rubocop/cop/sure/`):

| Cop | Flags | Allowed in |
|---|---|---|
| `Sure/NoAiEnv` | `ENV` reads of AI-looking names (section 4.7) | `app/models/ai/config_file.rb`, and `app/models/ai/legacy_env_config.rb` until the deprecated variables are removed |
| `Sure/AiClientConstruction` (6a) | `OpenAI::Client.new`, `Anthropic::Client.new`, `RubyLLM.context`. Not `Faraday.new`: a cop can't tell an AI host from another provider's | `app/models/ai/transport/**` |
| `Sure/AiOutsideCapsule` | `Ai::Capsule.outside`; setting the capsule's mark any other way (`Ai::Capsule.within`, `enter`, `leave`, `mark`, or writing `Fiber[:ai_capsule]`) | `outside`: `app/models/eval/**`, `lib/tasks/evals.rake`. `within`: `app/jobs/application_job.rb`. All: `app/models/ai/capsule.rb` |
| `Sure/NoPromptHeredoc` | heredocs over 10 lines inside `app/models/ai/**` and `app/controllers/**` | — |

**Architecture tests** (`test/architecture/`):

Some of these checks were built in other files, so look there before adding one:

| Named here | Where it is |
|---|---|
| `ai_presets_test` | `test/models/ai/preset_test.rb`, `test/models/ai/config_file_test.rb` |
| `ai_batch_fairness_test` | `test/jobs/ai/generation_job_test.rb` |
| `ai_conversation_bounds_test` | `test/models/ai/conversation_test.rb` |
| `ai_chat_mode_test` | `test/models/ai/router_test.rb` |
| `ai_diagnostics_test` | `test/models/ai/diagnostics_test.rb` |
| `ai_family_key_test` | `test/models/family/ai_routes_test.rb`, `test/models/ai/family_spend_test.rb`, `test/models/ai/down_marks_test.rb` |

- `ai_routing_matrix_test.rb`: every generation, judgement and conversation declares a feature
  that exists in `Ai::Routes::MATRIX`; every row has a lane, a consent level and a non-empty
  `sends:` list whose entries have i18n descriptions; every feature has a test file. Every key is
  snake_case and contains no provider or model name, and every `shadow_` key has a matching
  feature. Every `consent_as:` names a feature with the same consent level, and there are
  exactly six consent keys, each with an i18n row label.
- `ai_presets_test.rb`: every preset file loads, uses a known protocol and known capabilities,
  and has a fixture. `config/ai.example.yml` loads.
- `ai_config_test.rb`: the web and a Sidekiq process build the same `Ai::Config` snapshot from the
  same rows. A web process never loads `AI_CONFIG` or the deprecated ENV. For each of PR #4440's
  nine configurations, the deprecated ENV path produces the routes today's code resolves, and
  `ai:export_config` round-trips to the same digest.
- `ai_agreement_test.rb` (PR #4440's E2): across nine configurations plus mixed per-feature
  routes, every entry point gives the same availability answer.
- `ai_local_engines_test.rb` (6a): nothing under `app/models/ai/` references the local engines, and
  those engines don't reference `Ai::`.
- `ai_shadow_test.rb`: every class that declares `shadow` also declares `compare:` and has a
  `shadow_<feature>` row; no `Ai::Conversation` declares `shadow`; only `ComparisonSubscriber`
  receives shadow results.
- `ai_prompts_test.rb`: every `prompt` key has `<key>.txt.erb`; every `Family::AiPromptable` key maps
  to a file; every `<name>/<part>.<locale>.txt.erb` has a base `<name>/<part>.txt.erb` and an available locale; no locale
  YAML contains prompt text; no orphaned prompt files (a file is used by a key, a preset's default
  route or `config/ai.example.yml`).
- `ai_schemas_test.rb`: every `schema` is valid JSON Schema and OpenAI-strict-compatible, so one
  schema works on every transport.
- `ai_lane_test.rb`: finds AI jobs from the code, not a hand-written list, and checks each one's
  queue and failure policy, and that no job outside `Ai::GenerationJob`, `Ai::ShadowJob`,
  `Ai::ProbeJob`, `Ai::ToolJob` and `AssistantResponseJob` calls `Ai::`. It's the only check on
  queues, so there's no cop for them. There's no cop for the old provider lookups either: PRs 2
  and 6 delete those methods, so a call to one fails anyway.
- `ai_transport_contract_test.rb`: every transport passes one contract suite against recorded
  cassettes: valid JSON, bad-output fixtures (`<think>` tags, fenced JSON, wrong keys), error
  mapping (including each provider's context-length 400 → `ContextTooLong`), usage normalisation,
  proxy resolution, and reasoning effort (sent in both API forms, left out when unset, dropped on
  the 400 retry and kept on the unusable-output retry).
- `ai_escalation_test.rb`: invalid output from the first model escalates to the next route
  on the same endpoint without a down mark; a refused connection, or a local server's timeout or
  5xx, marks the server and skips its other entries; a cloud endpoint's 503 or 429 marks only that
  model, and the next model on the same gateway answers; a call on a family's own key never moves
  to the instance key or a local server; a list of four is tried to the end; two endpoint rows on one server share a down mark, and two local endpoints
  on one host (different ports) share a gate, with chat ahead of embedding; a busy local host
  never sends a call to the next route; an interrupted request is sent again on the same route; cloud routes never wait; a 401 or 402 marks only the key
  that got it; other `Refused` errors aren't retried.
- `ai_family_key_test.rb`: a family's key is used for its calls and the endpoint's key for
  everyone else's; a failing family key never retries with the endpoint's key; a family
  model never runs on the operator's key; a customised route is used in the family's order, and
  one of own models only never reaches an operator key; each limit stops only the paid entries
  it covers, and a model with no price stops; the super admin's pages never show own-key spend; a key-less
  endpoint is tried, and its 401 marks only the empty key down;
  family keys never appear in logs, Langfuse traces, the debug log, API responses or
  `ai:export_config`.
- `ai_feature_guard_test.rb`: every controller action that starts an AI feature declares
  `requires_ai` for it, and `requires_ai` reads nothing but `Ai.availability`.
- `ai_capsule_only_test.rb`: a transport called outside the AI capsules raises, including from a
  web request and a rule job.
- `ai_completion_hook_test.rb`: every generation that applies results calls its requester's hook
  once per applied batch.
- `ai_nested_call_test.rb`: a chat turn that calls `search_family_files` completes when the chat
  and embedding servers share one local host's gate, and the nested call is recorded with the
  chat's correlation id.
- `ai_gate_test.rb`: waiters go in lane order; an interactive call interrupts the lowest running
  lane by closing its connection, also while it's still reading its prompt, and never interrupts
  another interactive call; the typing hold keeps new background and prompt calls off the host
  and lapses at its cap; a background call raises `Busy` instead of waiting;
  with two or more slots one is kept for the interactive lane; the gate is sized from
  `parallel_requests` or llama.cpp's `total_slots`; cloud endpoints have none.
- `ai_batch_split_test.rb`: a stubbed model that refuses more than N items, and one whose answer
  stops at the output limit, both end with every item answered by splitting on the same route; a
  single item that can't fit escalates; a page no route can take marks the statement partial.
- `ai_batch_fairness_test.rb`: two families' imports on one AI thread against a stubbed cloud
  endpoint each get their first result before either import finishes.
- `mcp_ai_tools_test.rb`: an AI-dependent MCP tool is listed only when its feature is available
  for the token's user, except `search_family_files`, which is always listed and falls back to
  metadata search with the router's reason; no MCP request calls a transport; and, once #4628
  has landed, an `mcp:read` token never sees `import_bank_statement`, and sees
  `search_family_files` exactly when its scope allows documents. Both tools are `read_only?`
  according to whether they write, whatever the scope.
- `ai_documents_test.rb` (from 2e): a vault upload is indexed only when `embed` is available for
  its uploader and the uploader's switch is on; a search returns only documents the asking user
  may read; `search_family_files` is always listed and falls back to the metadata search with the
  router's reason; and, from PR 7, turning Documents on indexes each stored statement once, with no
  duplicate when `ProcessPdfJob` indexes the same statement.
- `ai_chat_mode_test.rb`: in external mode every chat entry point (chat page, API, "Dig in with
  AI", bills AI review) resolves to an agent route; in built-in mode none does; with the Chat row
  off (an `mcp_only` family before PR 7) all are unavailable; no other feature ever resolves to an agent endpoint.
- `ai_conversation_bounds_test.rb`: a model that keeps calling tools gets a final round without
  tools after `ai_max_tool_rounds`; a turn that passes `ai_response_timeout` stops and says so.
- `ai_consent_test.rb`: a feature whose `sends:` grows resolves to `:consent_outdated` for a
  family that agreed to the shorter list; one whose list shrinks stays consented; and, with
  the member switch (7d), a member a family admin turned off gets `:blocked_by_admin` for every user-started feature, can't turn
  their own switch back on, and their transactions still reach family-consented background
  features.
- `ai_diagnostics_test.rb`: the copied diagnostics contain no key, header value, agent setting,
  family name, prompt, transaction text or local host name.

**Testing an AI feature** (the helpers land in PR 2, replacing the stubs it and PR 6 delete; PR 7 backs them with table fixtures):

- **Fixtures.** From PR 7, `test/fixtures/ai_endpoints.yml`, `ai_models.yml` and `ai_routes.yml`
  give every test one configured setup (before PR 7 the helpers build the same setup as an
  in-memory `Ai::Config`): a cloud `openai` endpoint (`gpt-4.1-mini`, every LLM capability), a
  local `gpu` endpoint (`qwen3-8b`), an `embed` endpoint, a cloud `jev` endpoint and an `agent`
  endpoint, with every feature routed. Tests for "no AI" use `without_ai`.
- **Helpers** in `test/support/ai_test_helper.rb`:
  - `with_ai_routes(categorize: ["gpu/qwen3-8b", "openai/gpt-4.1-mini"]) { ... }` replaces the
    named features' routes for the block and expires `Ai::Config`;
  - `without_ai { ... }` empties every route, so every feature is `:not_configured`;
  - `stub_ai(:categorize, returns: { categorizations: [...] })` makes the feature's transport
    return that value (or `raises: Ai::Error::Timeout`), records the requests, and still runs
    coercion, instrumentation and the requester, so a test exercises everything but HTTP;
  - `with_ai_capsule { ... }` runs the block as if inside the `ai` capsule, for model tests
    that call a generation directly.
- **Cassettes.** Transport contract tests record with VCR, as today, under
  `test/vcr_cassettes/ai/<preset>/`. The contract suite's live mode is the same tests with VCR
  off, run only by the `ai-live` label with keys from repository secrets.

**CI gates on AI behaviour** (`.github/workflows/`):

- **Recorded evals on every AI change.** A PR that touches `app/prompts/**`, a generation class or
  its `schema`, `Ai::Schema` or `config/ai/presets/**` runs `evals:ci_regression` against
  recorded model responses. That's free and catches parsing, coercion and mapping regressions.
  Recorded responses can't judge a changed prompt, because the model never saw it. A run where
  more than half the samples failed with an outage error (`Eval::Outage`, the
  `Ai::DownMarks::FAILOVER` classes) fails as an infrastructure failure, not as a low score
  ([`pr-7a-eval-follow-up.md`](pr-7a-eval-follow-up.md)).
- **Live runs behind a label.** A maintainer adds the `ai-live` label to run, with keys from
  repository secrets:
  - the eval datasets against a live model, with the accuracy change against `EVAL_BASELINE` (or
    the last run) posted as a PR comment. This is the gate for prompt changes. 2c added the
    workflow but the label was never created, so every run was skipped and prompt PRs (#6096,
    #6099) were measured by hand; #6350 asks for the label. Without the key, the comment says
    the evals were skipped.
  - the transport contract suite's live mode against each cloud preset that has a secret
    (presets without one are skipped and listed). It's required before merging a transport
    change or an update to an LLM client gem (`ruby_llm` if adopted, `ruby-openai`,
    `anthropic`). Local presets stay on recorded cassettes.

  Today's `llm-evals.yml`, which runs on release tags, becomes the same job.

Each check starts with an explicit, commented allowlist of current violations. The allowlist may
only shrink, which a test also asserts. The last PR empties every allowlist.

## 18. Breaking changes

Any release can carry breaking changes. Each ships with a migration and an upgrade note.

| Change | What breaks | Migration | Upgrade note |
|---|---|---|---|
| AI configuration moves to `ai_endpoints`, `ai_models`, `ai_routes` and `AI_CONFIG` | Nothing at first. The old AI ENV still works, read by the workers as a deprecated config source; the release that stops reading it is named in the upgrade guide. | UI-configured installs: a data migration. ENV-configured installs: `Ai::LegacyEnvConfig` at every AI worker boot (section 4.5). | Deprecation warning in the worker log and on the AI settings pages. Run `bin/rails ai:export_config > ai.yml` and mount it as `AI_CONFIG`, or remove the variables and use the UI. |
| Global token budgets become model columns; Jev's pool size becomes an endpoint column | `LLM_CONTEXT_WINDOW`, `LLM_MAX_RESPONSE_TOKENS`, `LLM_MAX_ITEMS_PER_CALL`, `JEV_CONCURRENCY` | Mapped onto each model, or the Jev endpoint's `parallel_requests`, by the same two paths | — |
| `assistant_type` becomes chat mode; `ASSISTANT_TYPE` and `CATEGORIZATION_PROVIDER` overrides go | `mcp_only`, the family Jev choice | `mcp_only` → chat switched off on the AI features page (MCP is unaffected); the Jev choice of a single-family instance goes into the `categorize` route | Multi-family instances: the admin puts Jev in the route if wanted |
| Two-level consent (PR 7) | Background AI needs the family's consent per feature | Section 6 | Family admins review the AI features page; members get a notice |
| Jev through RubyLLM (PR 2) | A Jev endpoint on OpenRouter stops working until PR 5 brings RubyLLM 2.2; an endpoint at any path other than TypeSafe's `/v1/systemone` isn't supported | Section 7 | OpenRouter users wait for PR 5 or switch to a TypeSafe-style endpoint; anyone who needs another path opens an issue |
| Prompt overrides, one per feature | Overrides stored under provider keys | Section 8.3 | Shown only where an override was dropped |
| Three lane queues and the `ai_chat` capsule | `ai_high_priority`, `ai_low_priority`, custom `sidekiq.yml`, `SidekiqHealth::AI_QUEUES` | The `ai` capsule drains the old queues for one release | Update a custom `sidekiq.yml`; with several workers on one local host, set `RAILS_AI_MAX_THREADS=0` on all but one |
| `Ai::GenerationJob` and `Ai::ShadowJob` replace the AI job classes | Jobs queued under the old classes keep running: the classes stay for one release and hand their work to `Ai::GenerationJob` (#5769) | None | None; the classes go in the release after |
| `CategorizationComparison` → `Ai::Comparison` | A persisted table | Rows copied | — |
| The Jev choice becomes instance-wide (2d, until PR 7) | `families.categorization_provider` | A single-family instance's choice is copied to `Setting.categorization_provider`; several families: none | Multi-family instances: choosing Jev now applies to every family |
| A self-hosted Jev on http (2d) | Http was allowed only on loopback | An http Jev endpoint is `jev_local`, on any local host, with one request at a time unless `JEV_CONCURRENCY` is set, and no `calibrated_confidence` | Its answers are no longer withheld by the threshold |
| A malformed Jev answer (2d) | Withheld with a confidence of 0 | RubyLLM rejects it; that transaction is left uncategorized | — |
| `llm_usages.operation` values become feature keys | Usage history under old names | Rows rewritten | The usage page sums per feature |
| `llm_usages` has a row per request, grouped per call (PR 2a) | Queries that count rows as calls; the table grows with retries | Additive `call_id` and `status`; old rows count as one-request calls | The usage page still shows one row per call; a click shows its requests |
| The `embed` route picks the vector adapter | `VECTOR_STORE_PROVIDER` defaulting from `LLM_PROVIDER` | The deprecated ENV path maps it | Check which adapter `embed` uses |
| Smart-fill and smart-configure become asynchronous | Response shape of `smart_fills#create` and `smart_configurations#show` | System tests for both dialogs land first | The dialog shows progress |
| `AssistantMessage` stores the route that served it | Adds a column the mobile API reads | Additive | — |
| Chat storage moves onto RubyLLM 2.2's persisted chat (PR 6) | `acts_as_chat` / `acts_as_message` on Sure's `chats`/`messages`; new tables `ruby_llm_models`, `ruby_llm_tool_calls`, `ruby_llm_queued_messages`, `ruby_llm_usages`; `chats` gains `claim_token`, `claimed_until`, `cancelled`, `reply_error` and a `ruby_llm_model_id` FK; `messages` gains `role` and the persisted-reply columns. Dropped: the `tool_calls` table, `messages.type` (STI), `status`, `debug`, `provider_id`, `reasoning`, and `chats.error`, `instructions`, `latest_assistant_response_id` | Five migrations ([`pr-6-chat.md`](pr-6-chat.md#migrations)): tool rounds split into the shape RubyLLM replays, Gemini's signatures from `tool_calls.extra_content` into `ruby_llm_tool_calls`, `chats.error` into `reply_error`; the data move is irreversible | Stop workers and back up before migrating. The API keeps its fields (`type` is built from `role`) |
| The route chooses the chat model | The API's `model` parameter on chats and messages is accepted and ignored | None | API clients: `model` in the response says which model served the turn |
| Cancel statuses | `cancelled` added to `Import` and `Message` statuses; `RecurringTransaction::Suggestion` added | Additive (string enums) | — |
| The ENV override of the family confidence threshold goes | `CATEGORIZATION_CONFIDENCE_THRESHOLD` | None | Set it on the categorization page |
| The shadow rate moves from the family to the instance, and families opt in (PR 7) | `families.categorization_shadow_rate`, `CATEGORIZATION_SHADOW_RATE` | One family: its rate is copied to `Setting.ai_shadow_rates`; several: 0; every family with a rate today is opted in | Multi-family instances: the super admin sets the rate on the routes page, and each family turns on comparisons on its AI features page |
| Chat history budget comes from the model | `LLM_MAX_HISTORY_TOKENS`, `LLM_SYSTEM_PROMPT_RESERVE` | None | Set the model's `context_window` and `max_output_tokens` instead |
| `/settings/ai/*` replaces `settings/hostings` AI sections, `settings/ai_prompts`, `settings/llm_usage` | Bookmarks | Redirects for one release | — |

## 19. Delivery

Eight PRs after the spike, the first of them in five parts (2a to 2e), the second in four
(3a to 3d), the seventh in five (7a to 7e) and the eighth in two (8a and 8b). Each PR, and each part,
is its own PR into `main`, merged in order: 2a #4773, 2b #4774, 2c #4775, 2d #4765 and 2e #4771,
each stacked on the one before. 2a to 2d first shared #4765, because the maintainer wanted fewer
PRs; at about 18,000 changed lines that was too big to review, so they were split back at the
parts' existing commit boundaries, and #4765 now holds 2d (calls by @josh-sanders during
development of PR #4440). The spike branch (PR 1) is never merged; only its
report is in PR #4440, which holds the proposal documents, no code, and stays a draft until the
whole plan is done. These are calls by @josh-sanders during development of
PR #4440.

The order follows a principle, not a ban: **each PR replaces something outright, and avoids
duplicated work, wrappers and temporary code.** They're allowed where they make the whole order
clearly better; PR 4's few lines in today's chat are the one case, and PR 6 deletes them. Where
code isn't replaced yet, it keeps running as it does today, reading the same settings as the new
code, so the two never disagree. That keeps most reviews to one question ("is this replacement
right?"). A PR is as big as its replacement needs, and a replacement too big to review in one
piece is split into parts that each replace something whole, as PR 2 is. The principle, and
that it isn't a ban, is a call by @josh-sanders during development of PR #4440.

**From PR 7 on, each PR or part delivers one thing a user gets** (calls by @josh-sanders,
2026-12-08, after an outside review of PRs 7 to 9):

- **One outcome.** A reviewer can say in one sentence what an super admin, a family admin or
  a member gains. Models, migrations, controllers, views and jobs for that outcome land together;
  a part is never split by layer.
- **A line budget, as a guide.** About 1,000 to 3,000 lines of new production code, not counting
  deletions, tests, fixtures, generated files, documentation or locales. A part that's naturally
  smaller stays whole. One that's measured above the budget is split by user capability, and only
  where the code it replaces drops out whole, so the principle above still holds.
- **Done when.** Each part lists the checks it has to pass from the user's side (*Done when*,
  below), and a PR that changes settings pages carries screenshots.
- **One stack.** Parts that could be built in parallel are still stacked in order: they share the
  settings navigation, routes and the settings locale file.

**The first place to stop** was Milestone 1 (#6123, merged 2026-12-05): the top of stack #5504, landed on `main` through `refactor/ai-plumbing`: 2c to 2f, 3a, the generation windowing
(#5521) and the review follow-ups (#5550, #5608), landing together on `main` through
`refactor/ai-plumbing`, planned for the first alpha of December. From there only bug fixes are
stacked on #5504; each later PR, or part, is a feature on its own stack, a release and a place
to stop (calls by @josh-sanders, 2026-11-23).

**RubyLLM versions.** PR 2 built on 2.1.1; PR #4892 ships 2.2.0 (`~> 2.2`) on the 2f stack,
released ahead of PR 5 running. `Gemfile.lock` fixes the exact version each PR is tested with, so
a version changes only when a PR bumps it. When PR 9 lands, the Gemfile pins the version in use
(call by @josh-sanders during development of PR #4440).

**Why chat is PR 6.** Chat goes onto RubyLLM 2.2, so it follows PR 5. The gate doesn't wait for
it: today's chat takes the gate itself (PR 4). Configuration in the database (PR 7) follows chat,
because today's chat would otherwise need a wrapper to read the new tables. All three are calls
by @josh-sanders during development of PR #4440.

Each PR deletes the code it replaces, lands with its own checks, and has a reviewer guide: what
moved, what was deleted, what to read first. PRs are stacked so review can start early, and the
ones that rewrite hot files (`family.rb`, `assistant.rb`, the hostings files, the settings locale
file) land in the week after a release. Each PR moves its `# pipelock:ignore` tags with the lines
they annotate and says so. Each ends with **Still on old code**: what isn't replaced yet.

1. **RubyLLM spike**, judged against the criteria below, timeboxed to one week on the latest
   release of the gem at the start. It covers the three transport calls the criteria need:
   `generate` for `SuggestBillSetup`, one streaming chat turn with one tool (`converse`), and one
   `embed` call. Its result decides how PRs 2 and 6 are
   built. Either way it ends with a short note in `docs/llm-guides/ai-pipeline.md`: adopted or
   not, which criteria failed and what a later attempt would need.

   **Done** ([`rubyllm-spike-report.md`](rubyllm-spike-report.md); evidence on
   [`spike/ruby-llm`](https://github.com/josh-sanders/sure/tree/spike/ruby-llm), never merged).
   Every criterion below passes or needs a small fix in Sure's adapter; none fails. It recommends
   adopting `ruby_llm` 2.1.1, and adopting it stays a product decision (adopted by @josh-sanders during development of PR #4440, with the version policy above). Beyond the
   criteria it covered local servers in containers, the proxy, OpenRouter's free models,
   reasoning switches, Jev, Sure's tools in RubyLLM's loop and RubyLLM agents (section 8.4 is built on them), switching providers mid-chat, PDF
   import and local OCR, OpenAI vector stores, every RubyLLM 2.1 feature and its ecosystem gems,
   job runners and chat priority on one CPU (Sidekiq threads against Solid Queue and Async::Job
   fibers, llama.cpp's slots, interrupting background calls; section 11 is built on it), and a
   decisions register. PR 2c records live cassettes for Anthropic's and OpenAI's successful
   paths before relying on them: the spike's keys had no credits.
2. **Generations: every AI call except chat**, in five parts, merged in order (2a to 2e). Each is
   its own PR into `main`, stacked in order (2a #4773, 2b #4774, 2c #4775, 2d #4765, 2e #4771). All five land in the same release. Today's AI job classes stay
   for one release as shims that hand their work to the new jobs (#5769), so the queues need no draining. Each part replaces something whole, so `main`
   works between them, and each brings a transport call only with its first caller. The target
   release was v0.7.7 (call by @josh-sanders during development of PR #4440); with 3a and the
   follow-ups, they now land in the first alpha of December (see "The first place to stop"
   above).
   #3422 (vault statements indexed and readable by chat tools) lands before 2e: 2e's PR is
   stacked on 2d (#4765) and #3422, and moves #3422's pieces onto the plumbing (call by @josh-sanders
   during development of PR #4440; section 5.5).
   - **2a. Transports and instrumentation.** The `compatible` and `anthropic` transports with
     `probe`, `Http`, `Ai::Error` (with `NoCredit` and `ModelMissing`), the
     per-attempt time budget, the instrumentation subscribers, usage per
     request with the usage page grouped per call (`llm_usages.call_id` and `status`), both
     tracing modes, and the proxy fix (with loopback skipped). `AiHealth::Probe` calls `transport.probe`, which fixes
     drift bug 6. Adds the transport contract test and the AI test helpers (section 17). Each
     value or helper lands with its first caller (call by @josh-sanders, 2026-11-08): model
     capabilities, endpoint location and the `jev` protocol with 2b's `Ai::Config`;
     `Ai::Result`, the correlation id, `with_ai_cassette`, the model's context window, output
     limit and batch size with 2c; model prices and `cost_for` with PR 7's presets, which first
     carry prices.
     *Deletes:* `AiHealth::Probe`'s own clients.
     PR #4773. Implementation plan: [`pr-2a-transports-and-instrumentation.md`](pr-2a-transports-and-instrumentation.md).
   - **2b. Routing and consent.** `Ai::Config` (adding model capabilities and the
     endpoint's location to 2a's value types), built in memory in each process by
     `Ai::LegacyEnvConfig` from today's ENV and `Setting` fields with the table in section 4.5
     (so the web and the workers can disagree, as they do today, until PR 7);
     `Ai::Routes` with its `sends:` manifest, `Ai::Router`, `Ai::Consent` with the user switch,
     `Ai.available?`, `AiFeatureGuard`, `Family::AiSettings` and `Sure/NoAiEnv`. Every non-chat
     availability check asks the router, which fixes drift bugs 1 and 5. The user switch keeps
     today's checks until PR 7 (section 6). #3422's indexing job, if it has landed, asks
     `Ai.available?(:embed)` with the uploader's switch (section 5.5). Adds the agreement test, with chat's entry points on its allowlist until PR 6.
     *Deletes:* the non-chat availability checks and their test stubs.
     PR #4774. Implementation plan: [`pr-2b-routing-and-consent.md`](pr-2b-routing-and-consent.md).
   - **2c. Generations.** `transport.generate` with the JSON-mode policy, `Ai::Result`, the
     correlation id (`Ai::CallContext.job`, the Langfuse session, OTel `session.id` and
     `llm_usages.metadata`), `Ai::Generation`,
     `Ai::Requester`, `Ai::Batch` with per-item costs and splitting on overflow,
     `Ai::GenerationJob` with small batches, failover and escalation down the list (section 5.4), the ERB prompt files with the key collapse (section
     8.3), and reasoning effort on route entries (#3605) with its per-preset mapping. Its only
     source before PR 7 is the legacy `openai_reasoning_effort` setting (section 4.5), which #3605,
     rebuilt on 2c, adds. #3193 (match existing merchants only) is also built on top of 2c's
     `DetectMerchants`, as an option on the merchant-detection rule action. Features:
     `bill_setup`, `categorize` (the generation), `detect_merchants` and `enhance_merchants`, each
     with its requester. Lanes map onto today's two queues (interactive → `ai_high_priority`,
     prompt and background → `ai_low_priority`) until PR 4. Records live cassettes for
     Anthropic's and OpenAI's successful paths before relying on them (the spike's keys had no
     credits). Adds the recorded-eval CI gate, the `ai-live` workflow (the label itself was never
     created: #6350), and the batch fairness and split tests.
     *Deletes:* the eight workers for those features (`AutoCategorizer`, `AutoMerchantDetector`,
     `ProviderMerchantEnhancer` and `BillSetupSuggester`, for both providers), their three job
     classes and `Family#resolved_categorization_provider`. PR #4775. Its calls
     (by @josh-sanders during development of PR #4440): the deprecated ENV lists only the
     preferred LLM in each generation route, so failover never sends data to a provider that
     wasn't chosen; bill setup follows the same JSON policy as the other features; one folder per
     prompt (`app/prompts/<name>/instructions.txt.erb` and `input.txt.erb`); and both transports
     use `with_schema`, Anthropic through its native `output_config`, once a live check with a
     funded key shows the current Claude models accept it.
     Implementation plan: [`pr-2c-generations.md`](pr-2c-generations.md).
     Follow-up (#5077): runs are O(N²/B), because each job reloads every remaining item;
     the fix, windowed requesters and a run snapshot, is planned in
     [`ai-generation-windowing.md`](ai-generation-windowing.md).
   - **2d. Jev and shadow runs.** The `jev` transport as a thin adapter over RubyLLM's `judge`, so
     Jev's requests pass the gate and the usage path like every other call; `Ai::Judgement` and
     `categorize`'s judgement; `Ai::ShadowJob` and `Ai::Comparison` for any feature;
     the shadow job reading the family's rate as today until PR 7 (section 8.2). Jev reaches
     TypeSafe-style servers at `<base>/v1/systemone`, today's default and self-hosted servers. A
     Jev endpoint on OpenRouter stops working until PR 5 brings 2.2, and an endpoint at any other
     path isn't supported; the release notes say so, and an issue can bring a path back if
     someone needs it (call by @josh-sanders during development of PR #4440).
     *Deletes:* `Provider::Jev`, `Family#shadow_categorization_provider`,
     `CategorizationComparison` and `families.categorization_provider`. PR #4765.
     Its calls (by @josh-sanders during development of PR #4440): the Jev choice becomes one
     instance-wide setting until PR 7, copied from a single-family instance's column, so the
     deprecated ENV routes `categorize` to Jev or the LLM with no per-family condition and
     `shadow_categorize` to the other; and the deprecated ENV's `categorize` route lists one
     entry, so a Jev outage never sends a batch to the LLM.
     Implementation plan: [`pr-2d-jev-and-shadow-runs.md`](pr-2d-jev-and-shadow-runs.md).
   - **2e. Documents.** `transport.embed`, `extract_pdf` with the per-upload "Read as" switch,
     Auto's input step tuning itself per account, pages batched by `Ai::Batch` with no page limit,
     the extraction checks offered for review, the hardened page rendering, and OCR route entries,
     local through chat or Mistral and Cohere through `RubyLLM.ocr` with their presets (section 8.1), `embed` and `search_documents`, and the OpenAI
     vector store fixes (section 5.5). With #3422 landed: its indexing job on `embed`'s lane,
     `search_family_files` always listed with its metadata fallback (section 14), and
     `get_document_text`'s note on scans. Adds the documents test.
     *Deletes:* the four PDF and statement workers, the usage recorders, the per-worker tracing,
     `preferred_llm_provider`, and their test stubs. `llm_provider_order` stays while today's chat
     uses it (`Assistant::Provided#get_model_provider`) and goes with it in PR 6, and so does
     `Provider::Openai::UsageCost`, which chat's usage rows still use.
     PR #4771, after 2d (#4765) and #3422, branched on both. Its calls (by @josh-sanders during
     development of PR #4440): OCR ships as code and tests, configurable only from PR 7, so
     "Read as: OCR" is greyed out until then (no new ENV or settings fields); Mistral and Cohere
     OCR ship with stubbed tests, marked untested live until someone records them with a key;
     files that earlier removals left in OpenAI's Files API get a release note, not a
     clean-up task; and `OPENAI_SUPPORTS_PDF_PROCESSING=false` keeps turning PDF import off, as
     today, until PR 7 makes it an admin's per-model setting.
     Implementation plan: [`pr-2e-documents.md`](pr-2e-documents.md).
   - **2f. Release e2e.** PR #4892 (with ruby_llm 2.2 and the review fixes) adds
     `test/e2e/ai/`: the features through their jobs and pages on free live models (Kilo's
     `kilo-auto/free`, OpenCode Zen's Jev, Cohere's embeddings into pgvector on a trial key),
     configured through the AI ENV, run by `ai-e2e.yml` on every `v*` tag. Implementation plan: [`pr-2f-release-e2e.md`](pr-2f-release-e2e.md).

   *Still on old code after 2e:* chat, through `Assistant`, `Provider::Openai` and
   `Provider::Anthropic`'s chat methods and `Chat.default_model`, reading the same ENV and
   `Setting` fields. Smart-fill, smart-configure, document embedding and the MCP AI tools call
   their requesters on the web thread, as today. Configuration is still edited on the hostings
   page, and the web and the workers each build `Ai::Config` from their own ENV, as they resolve
   settings today, until PR 7 (call by @josh-sanders during development of PR #4440). The
   upgrade guide says to give the web and the workers the same AI variables.
3. **Off the web thread**, in four parts, each its own PR into `main` (call by @josh-sanders,
   2026-11-16):
   - **3a. Capsule, shared state and probes.** `Ai::Capsule` and its job hook, `Ai::SharedState`
     for what a job hands to the web, and `Ai::ProbeJob` keeping #3155's cache.
   - **3b. Bill suggestions and stopping AI work.** Smart-fill and smart-configure through
     `RecurringTransaction::Suggestion` and a Turbo Stream. Cancellation: the `cancelled`
     statuses, `ai_cancelled?` on each requester, and the checks in the plumbing (section 12).
   - **3c. Documents and MCP tools.** Non-PDF document embedding as a job, and the two MCP AI
     tools' model calls through `Ai::ToolJob` and its result handoff; the one change an MCP client
     sees is that `import_bank_statement` becomes idempotent (section 14).
   - **3d. Capsule-only.** Enforcement, now that no AI call is left on a web thread, with the
     capsule-only and completion-hook tests. The tests raise; production keeps logging, because a
     call that slipped through is slower, not wrong (decided in the #5077 close-out, 2026-12-18).

   PR 4 starts from 3a and merges between 3a and 3b, so the interactive work 3b and 3c move into
   jobs lands on the `ai_chat` thread instead of waiting behind background work. 3b and 3c are
   built in parallel with PR 4. Implementation plan: [`pr-3-off-the-web-thread.md`](pr-3-off-the-web-thread.md).
4. **Sequencer.** The three lane queues replacing `ai_high_priority` and `ai_low_priority` (the
   `ai` capsule drains the old two for one release), the `ai_chat` capsule, one gate per local
   host in RubyLLM's instrumenter sized from the server, Rules 1 to 3 with streamed background and
   prompt calls on local hosts that the gate interrupts by closing their connection, #4444's
   typing hold moved into the gate, #4237's health signals on the new queues, and the gate state
   the chat watchdog reads.
   Today's chat doesn't go through RubyLLM yet, so `Assistant::Responder` holds the gate in the
   interactive lane around each provider request: a few temporary lines that PR 6 deletes. Chat's
   own requests can't be interrupted, and never need to be. Replaces #4444's fetch class. Adds the lane and
   gate tests and the sequencer cases of the escalation test.
   Merges after 3a and before 3b. Implementation plan: [`pr-4-sequencer.md`](pr-4-sequencer.md).
   The AI generation outbox comes with it as its own PR
   ([`ai-generation-outbox.md`](ai-generation-outbox.md)): a rule run's AI job is recorded with
   its count and delivered again, never given back.
   Built and in review: the outbox (#5745), 4a (#5756) and 4b (#5758).
   After #5504, the outbox and PR 4 (in three parts, 4a–4c) land as one stack, and 3b and 3c as
   four feature PRs (bill suggestions, stopping a PDF import, documents, MCP tools) based on it,
   then 3d: [`stack-sequencer-off-the-web-thread.md`](stack-sequencer-off-the-web-thread.md).
   Two more layers go on top of 4c: `DocumentFile`, the file handling that isn't AI, then one
   document reading that statements and the receipt PRs (#4425, #5703) share, with images as
   input and every photo cleaned before it's sent (calls by @josh-sanders, 2026-12-03):
   [`shared-document-reading.md`](shared-document-reading.md).
5. **RubyLLM 2.2 — delivered.** 2.2.0 (`~> 2.2`) ships on the 2f stack (PR #4892, `28cd75e61`).
   The recorded tests replayed and the live ones recorded again; Jev on OpenRouter works again
   (#1264: `…/alpha/decisions`, verified live 2026-11-12 — STARBUCKS → Coffee Shops 0.67,
   PAYROLL → Salary 0.99). The chat-storage spike has run —
   [`chat-storage-spike-report.md`](chat-storage-spike-report.md), branch `spike/chat-storage` —
   against the four cases of Sure's own claim spike (two Retry requests at the same moment, a
   lapsed claim, a message sent mid-turn, an approval clicked twice), plus cancel-from-another-
   process and the per-attempt ledger. All pass on 2.2.0. **Its result decided PR 6's storage:
   RubyLLM's persisted chat** — `acts_as_chat` / `acts_as_message` on Sure's own `chats`/
   `messages`, with the gem's `ruby_llm_models`, `ruby_llm_tool_calls`,
   `ruby_llm_queued_messages` and `ruby_llm_usages` tables (call by @josh-sanders during
   development of PR #4440). Sure's own claim is not built. The upgrade checklist is the
   table of RubyLLM commits since 2.1.1 in
   [`pr-2a-transports-and-instrumentation.md`](pr-2a-transports-and-instrumentation.md#rubyllm-from-211-to-main-what-lands-with-22).
6. **Chat**, on RubyLLM 2.2's persisted chat on Sure's tables (section 8.4): `Ai::Conversation`
   driving `complete` around `ChatAgent` and `SureTool`; `converse` on the compatible and
   Anthropic transports with a provider slug per endpoint and the agent mode with OpenClaw's
   headers; chat mode (read from today's `assistant_type` until PR 7); today's `mcp_only` rule
   as one line in `Ai::Consent` (section 6); failover at the start of a turn; bounded turns;
   the serving route on each message; approvals for destructive tools; Stop, Retry and messages
   sent mid-turn; and every chat entry point behind `requires_ai :chat` ("Dig in with AI", the
   bills AI review, and #3442 if it merged first). `previous_response_id` and Gemini's
   placeholder signature are dropped (section 8.4). Deletes the chat paths of `Provider::Openai`
   and `Provider::Anthropic`, `Chat.default_model`, `get_model_provider` and the `Assistant::*`
   classes listed in section 8.4, and empties both allowlists. Ports #5711's Retry and
   failed-reply tests and #5078's replay prefix test. A reply that fails after running tools
   keeps them in the history, so neither Retry nor the next message runs them again; the API
   retry endpoint works again (202, or 422 when nothing failed) and, as for a new message, the
   client polls for the reply, which a job writes after the response.

   **Spikes A–E ran first (2026-12-03)** on the throwaway branch `spike/chat-pr6`, on RubyLLM
   2.2.3: Sure's real tables and the five migrations, the driver and claims (the storage spike's
   8 cases, the #1664 raising tool, two drivers, the round cap, the deadline, the gate's
   interrupt, Sidekiq shutdown, the capsule), history and bytes, live transports (llama.cpp,
   Kilo, Haiku, `gpt-5-mini`, OpenClaw) and the chat page in a browser. Results are in
   [`chat-storage-spike-report.md`](chat-storage-spike-report.md) part 2 and are folded into
   section 8.4. Upstream: crmne/ruby_llm#1923 (refreshes on turbo-rails before 2.0.21).

   **Delivery plan:** [`pr-6-chat.md`](pr-6-chat.md) (2026-12-03): spikes A–E (Sure's real tables, the
   driver and claims, history and bytes, live transports, a UI prototype), five migrations,
   and four feature PRs continuing stack #5504 above #6087: 6a chat runs on RubyLLM, 6b Stop,
   Retry and messages sent mid-turn, 6d the external assistant and chat's entry points, 6c ask
   before a destructive change (after #5708; moved out of the stack to #6574, a PR on `main`). PR 6 deletes only the chat paths of
   `Provider::Openai` and `Provider::Anthropic`; their config-reading remainder goes with PR 7
   (calls by @josh-sanders, 2026-12-03).
7. **Configuration in the database**, in five parts, each its own PR into `main` and each a
   release. PR 7 is the one PR built by layer and by feature at once: tables and a loader, the
   instance pages, and the family's consent page. Split by feature, each part replaces something
   whole and is a place to stop (call by @josh-sanders, 2026-11-23). 7a comes first; 7b needs 7a;
   7c needs 7b; 7d needs only 7a; 7e needs 7b and 7d. They are stacked in that order. The
   family's own keys are 7c, ahead of consent, because three issues ask for them (#3037, #4776,
   #5837) and they need only the instance's endpoints (call by @josh-sanders, 2026-12-08).
   - **7a. Config tables and the config file** (delivery plan:
     [`pr-7a-config-tables.md`](pr-7a-config-tables.md)). The tables (`ai_endpoints`, `ai_models`,
     `ai_routes`), presets, `Ai::ConfigFile` and `AI_CONFIG`, `ai:export_config`, the data
     migration of UI-stored settings, the version stamp, and the source rule. `Ai::Config` now
     reads the tables, and `Ai::LegacyEnvConfig` loads its structure into them as a deprecated
     source, so the hostings page keeps working: what it saves is loaded into the tables. Presets
     carry their provider's JSON-schema dialect, so Sure drops what a provider's strict mode
     refuses (Cohere refuses nullable objects and integer `minimum`; 2c's `auto` then falls to
     `none`), rather than 2c's fallback changing (call by @josh-sanders during development of PR
     #4440, after 2e's live testing). That fixes drift bug 4. The `embed` endpoint has its own
     `extra_headers`, sent on embedding requests and by its health probe alike, so an embedding
     server behind a gateway that needs a header on every request (Cloudflare AI Gateway's
     authenticated mode, Helicone) works; set through `AI_CONFIG` here and on 7b's pages; until
     then embedding requests send none, as on `main` (call by @josh-sanders during development of
     PR #4440, after #4774's review). RubyLLM's `embed` takes no headers, on 2.1.1 or `main`,
     unlike `complete`; the public way is a provider's `headers` override, merged into every
     request, unless RubyLLM adds headers per context by then (requested in crmne/ruby_llm#1556).
     The test helpers switch to the new fixtures. Adds the config test.
     **RubyLLM's model registry stays current** (found reviewing PR 6 against the Chatwoot
     lessons, call by @josh-sanders 2026-12-07). From PR 6, `acts_as_chat` makes RubyLLM keep its
     registry in `ruby_llm_models`: the first chat turn copies the gem's list there, and every
     process then reads it from the table, not the gem. A RubyLLM upgrade therefore brings no new
     models, prices or capabilities, and `llm_usages` costs for every feature stay at that first
     copy. RubyLLM's own refresh (`ruby_llm:load_models`) won't do: it marks the rows of models the
     gem doesn't list as unlisted, or deletes them, which covers every local model a chat uses.
     7a prices calls through RubyLLM, with each `ai_models` row's cost per million tokens in
     place of the registry's (`RubyLLM.config.price`; call by @josh-sanders 2026-12-08: "it
     allows custom pricing to supplement the built-in pricing"), and refreshes the registry
     after an upgrade without touching the rows of models Sure declares itself. Tested with a stale registry and a chat on a local
     model.
     *What a user gets:* the web and the workers read the same rows, so they can't disagree, and
     a home lab or multi-tenant admin configures everything in one file.
     *Still on old code:* the hostings AI sections edit the old `Setting` fields, loaded into the
     tables; families have no AI features page, and background features run without family
     consent, as before. 7a records the loaded digest in `Setting.ai_config_digest` only; each
     worker's own digest and the "different AI config" warning are 8a's.
     *Done when:* an install configured by ENV, by the hostings page, or by neither, upgrades
     without being configured again; `ai:export_config` output loads back unchanged; the web and
     a worker resolve the same route; a setting owned by `AI_CONFIG` can't be overwritten.
     **Eval follow-up** (delivery plan: [`pr-7a-eval-follow-up.md`](pr-7a-eval-follow-up.md), on
     top of 7a; follow-up to #6330). An eval run that mostly measured an outage fails as one, a
     sample with no answer says how much of its batch was answered, the eval runs the installed
     route's prompt or `EVAL_PROMPT`, `evals:ci_regression` takes `EVAL_BASELINE`, and
     `ai-live.yml` says when it skipped its evals.
   - **7b. Instance AI pages** (delivery plan:
     [`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md)). The instance pages (endpoints with presets, models, routes with
     each entry's overrides: JSON mode, prompt, reasoning effort) replace the hostings AI
     sections, and become read-only with "Set by the AI config file" under `AI_CONFIG`. The
     endpoint form requires a model once a base URL is set, and keeps the local-server help
     today's OpenAI section has (#4408). The hosting guide (`docs/hosting/ai.md`) covers a server
     on the Docker host, such as Ollama run natively on macOS (#4649), as an endpoint instead of
     `OPENAI_URI_BASE` and `EMBEDDING_URI_BASE`: the `ollama` preset, URL
     `http://host.docker.internal:11434/v1`, location `local` (plain http is allowed only for
     local endpoints), used by the `embed` route as well as chat. Behind the proxy,
     `host.docker.internal` goes in `NO_PROXY`.
     The pages read everything they show from `Ai::Config`, never the web process's ENV or
     `Setting`, which closes three gaps the hostings AI sections keep after 7a (#6294 review):
     the external assistant's credential fields lock when only the worker has
     `EXTERNAL_ASSISTANT_URL`/`_TOKEN`, while model discovery still uses the web's empty
     credentials, so no other agent can be picked; the categorization provider notice and
     threshold form follow the web's ENV and saved setting, not the loaded Jev route; and a
     locked `OPENAI_REQUEST_TIMEOUT` field shows the web's timeout, not the endpoint's.
     The hosting guides change with them (also from that review): `docs/hosting/docker.md`
     says how to add an agent endpoint and a `chat` route to `AI_CONFIG` before choosing
     External; `docs/hosting/ai.md` tells an operator using `.env.ai_config_secrets` as an
     `env_file:` to keep it, and deletes it only once the values are in a secret store; and its
     routing paragraph loses the global ENV override and `ASSISTANT_TYPE`, which 7a retired,
     keeping "External" and each family's assistant type in Settings.
     Evals run each route's prompt (the 7a eval follow-up already does), so a prompt picked here
     is what `evals:run` measures, and `EVAL_PROMPT` measures a candidate before it's picked.
     *What a user gets:* a self-hoster sets up AI on its own pages, with presets, instead of ENV
     and the hostings form.
     The family controls on the hostings page move too (call by @josh-sanders, 2026-12-12): the
     assistant type to `/settings/ai/features`, which 7d grows into the AI features page, and the
     confidence threshold and shadow rate to `/settings/ai/categorization`, so the hostings page
     loses its AI section.
     An endpoint may have an optional monthly spending limit on the operator's key, and the
     endpoints page shows each endpoint's spend against it. At the limit only paid models stop,
     and a model is free only when priced at $0 explicitly. This adds `Ai::Spend`, the router's
     `priced` line and `:cost_cap_reached` (call by @josh-sanders, 2026-12-12).
     An endpoint's chat identity (`chat_provider`) gains a digest of its base URL, so an edited
     URL never receives the old gateway's reasoning or signatures. This closes #6389.
     *Still on old code:* nothing at instance level; the family side is 7c's and 7d's.
     *Done when:* an admin sets up a cloud endpoint from a preset and a local Ollama endpoint,
     and routes each feature to an ordered list of models; a model without a capability a
     feature needs can't be picked; a feature with no usable model says so; keys are never
     shown back; pages owned by `AI_CONFIG` are read-only.
     Endpoints and routes stay in one part. The hostings AI sections keep an endpoint's key, URL
     and model together, so endpoints shipped without routes would leave the hostings page editing
     the model fields meanwhile: one setting in two places. If 7b, once built, is above the line
     budget, it's split only where a hostings section drops out whole (call by @josh-sanders,
     2026-12-08).
   - **7c. A family's own keys, models, routes and spending limits** (delivery plan:
     [`pr-7c-family-keys.md`](pr-7c-family-keys.md)). `ai_endpoint_credentials`,
     `ai_family_models`, `ai_family_routes` with their entries, and the two family limits
     (section 4.2). It adds three pages:
     - the family keys page (`/settings/ai/keys`, family admins): a Spending card; each cloud
       endpoint that isn't an agent, with a "use our own key" field masked like every key; and
       the family's models on its keys;
     - the family routes page (`/settings/ai/family_routes`): each feature as "Instance default"
       or "Customised", with "Off" shown as "Not configured";
     - the families page (`/settings/ai/families`, super admins): each family's spend on the
       operator's keys and the operator's limit for it.

     Saving a key enqueues a probe with it; the result arrives by Turbo Stream, and the web never
     calls a model. The router builds the family's route, with each entry's key, and its `priced`
     line gains the family limits. A call with no key is sent anyway, and down marks, per key,
     skip a paid endpoint that refuses it (section 5.4).
     Family keys, models and routes don't serve `embed` or the shadow routes until 7e, which
     builds section 5.5's confirm and the dimension check (call by @josh-sanders, 2026-12-12).
     It also adds `llm_usages.family_key` and the family key test, and needs 7b.
     Per-family routes, family models without a price, no per-model switch, the operator's limit
     per family, and who sees which spend are calls by @josh-sanders, 2026-12-12. They replace
     "the family's models first" and `families.ai_instance_models`.
     An endpoint deleted by a reload, or on 7b's page, deletes every family key, model and route
     entry on it, as section 4.4 says. The loader logs and records how many families lost them,
     and 7b's delete dialog names that count first. Retiring endpoints was rejected (call by
     @josh-sanders, 2026-12-12).
     *What a user gets:* a household picks the models each feature uses, from the operator's and
     from its own provider account, and sees its spending against its limits, without asking the
     super admin. The operator limits what each family spends on the operator's keys. This
     replaces #4776's family provider settings (its onboarding step landed as #5808; its document
     stores are 7e's; its agent instructions and telemetry stay in #5837).
     *Still on old code:* nothing; a member can't yet be switched off (7d).
     *Done when:*
     - a family's key is used for that family's calls only, and a family model never runs on the
       operator's key;
     - a customised route is used in the family's order, and an uncustomised one uses the
       instance route;
     - a key-less paid endpoint is marked down once and then skipped;
     - each limit stops only the paid entries it covers, and a $0 model keeps running;
     - the super admin never sees a family's keys or own-key spend;
     - a key is never shown back;
     - one family's 429 doesn't mark another family's key down.
   - **7d. The family AI features page and consent** (delivery plan:
     [`pr-7d-features-consent.md`](pr-7d-features-consent.md)). The family AI features page with
     chat mode and each feature's switch and manifest: `families.ai_consents`, the consent
     migration (an `mcp_only` family gets chat switched off, and PR 6's `mcp_only` line goes),
     member emails, `:no_family_consent` and `:consent_outdated`. `assistant_type` stays, as
     `builtin` or `external`, shown as "Chat mode" (no `chat_mode` rename; call by
     @josh-sanders, 2026-12-16). Turning Documents on indexes the stored statements not yet
     indexed, and turning it off deletes nothing (section 5.5). Adds the consent test.
     *What a user gets:* a family admin sees and controls which AI features run on the family's
     data, and members are told when a background feature is turned on.
     *Still on old code:* the shadow rate, the embedding settings and file retention, 7e's.
     *Done when:* each feature turns on and off on its own, and turning chat off leaves the rest;
     consent is stored against the manifest's version, and a changed manifest asks again;
     members get the email when a background feature is turned on; an `mcp_only` family keeps
     the behaviour it had.
     **Onboarding "No AI" (#4779; proposed 2026-12-12, confirmed in 7d's plan 2026-12-16).** #5808's
     Tools/AI step today turns off only the answering user's `ai_enabled`.
     - A family admin's "No AI" leaves every family feature off. A new family already starts that
       way, so nothing is written.
     - "Built-in AI" links to the AI features page, where each feature is turned on with its
       manifest.
     - **Decided 2026-12-16 (after the build):** while every row is off, an admin who is the
       household's only member and chooses Built-in or External also turns every row on; the step
       says so, with what each row sends folded beneath. With other members the household is
       decided on the AI features page. Both levels stay opt-in ("No AI" is the default).
     - A member's answer still changes only their own switch.
     - Answering onboarding again never turns off a feature already consented to. That is done on
       the AI features page.
     - The step's wording says what the choice covers.

     Every LLM path goes through `Ai::Router`, so the consent check also covers queued jobs and
     the API. With the routing table's `sends:` list as #4779's audit, 7d closes #4779.
   - **7e. Shadow runs, embedding settings and file retention** (delivery plan:
     [`pr-7e-shadow-embedding-retention.md`](pr-7e-shadow-embedding-retention.md)). The shadow comparison switch on
     the AI features page, with `Setting.ai_shadow_rates` replacing `families.categorization_shadow_rate` (section
     8.2). Each embedding model carries its search score threshold, for the OpenAI store and
     pgvector alike (default 0.3), and 7e resolves an embedding model whose dimensions don't match
     the chunks table, where 2e fails with `InvalidOutput` (calls by @josh-sanders during
     development of PR #4440). Changing a family's `embed` route leaves the old store's copies in
     place until a family admin confirms re-indexing or deleting them (section 5.5).
     With that confirm in place, 7e lets a family's own key serve `embed`, which 7c leaves on
     the instance's route (call by @josh-sanders, 2026-12-12). The family's key runs the
     instance's one embedding model; families don't choose their own (call by @josh-sanders,
     2026-12-16). The shadow routes stay the operator's.
     **Calls 2026-12-16 (planning 7e, @josh-sanders):** the shadow rate moves to the instance per
     feature as §18 says (one family: copied; several: 0 with an upgrade note), because a shadow
     run is the operator's deliberate experiment; shadow results show the family its own and the
     operator only totals (§8.2, §13); pgvector gets one chunks table per vector size; search reads
     only the current model's copies (§5.5).
     File retention moved here from PR 8 (call by @josh-sanders, 2026-12-08): it's the family's
     Documents row, and the re-indexing above is what keeping a file is for.

     **File retention**, on the AI features page's Documents row, set by a family admin
     (call by @josh-sanders, 2026-11-13). Two switches, defaulting to 3c's behaviour:
     - **Keep uploaded documents after indexing** (default off). Off, the file of a non-PDF document
       is purged once the vector store has it, as 3c does. On, it's kept, so 7e's re-indexing
       (a new embedding model, Documents turned on) covers these documents too, without a new upload.
     - **Keep statement and PDF import files** (default on, as today). Off, a statement's or PDF
       import's file is purged once it's processed and indexed. The vault keeps the record, its
       extracted rows and checks, and the vector store's copy, but loses what reads the file: the
       download, `get_document_text`, "Read again as…", and re-indexing. `AccountStatement`'s
       `original_file_attached` validation allows a purged file, and the vault shows "file not
       kept". The switch's help text lists these before it's turned off.

     Neither switch deletes anything already stored when it's flipped. Turning one off applies to
     files processed from then on.

     *What a user gets:* an admin sets each feature's shadow rate and each embedding model's
     threshold, and a family keeps control of its documents, and their files, when its embedding
     route changes.
     *Still on old code:* nothing; from here every process reads the same rows.
     *Done when:* changing the embedding model deletes nothing until a family admin chooses to
     re-index or delete; a model whose dimensions don't match is caught before indexing; a
     family turns shadow comparisons on without affecting others, and shadow calls are told apart
     from real ones in usage; flipping a retention switch deletes nothing already stored.
8. **Health and settings pages**, in two parts, each its own PR into `main` (call by
   @josh-sanders, 2026-12-08): health answers "is it working?", usage "what is it doing and
   costing?".
   - **8a. Health** (delivery plan: [`pr-8a-health.md`](pr-8a-health.md)). The health page (lanes, down marks, AI threads per worker, rates, the context
     window check, where the config came from with each AI worker's loaded digest and the "AI
     workers have different AI config" warning, "Copy diagnostics"), and each row's status on the AI features page with the
     "AI unavailable" banner. Adds the diagnostics test. Needs 7b, and 7d for the AI features page.
     A read-only **Tracing panel** (call by @josh-sanders, 2026-12-12) shows:
     - the mode (`Ai::Instrumentation.mode`: content, metadata or off);
     - where it sends data: the Langfuse host, or the OTLP endpoint's host, never keys or
       headers;
     - whether prompts and outputs leave the server;
     - a warning when both Langfuse keys and `OTLP_ENDPOINT` are set, which today is only a log
       line.

     Configuration stays in ENV (`LANGFUSE_*`, `OTLP_*`). It is a service's connection, not AI
     model configuration, as with `QDRANT_*`.
     *What a user gets:* an admin sees which endpoint, model or lane is down and why a feature
     can't run.
     *Done when:* every feature that can't run says why, in words; two AI workers that loaded
     different config digests are named on the health page; probes use the same transport
     settings as real calls, and the PDF checks probe the `extract_pdf` route's models on
     their own endpoints, not chat's (#6294 review); the diagnostics copy carries no keys, headers,
     family names, prompts, transaction data or local hostnames; the Tracing panel shows the mode
     and destination. Health and evals agree on what
     "down" means: both read the `Ai::Error` classes in `Ai::DownMarks::FAILOVER`, which the
     eval outage check already uses.
   - **8b. Usage and the move to `/settings/ai`** (delivery plan: [`pr-8b-usage.md`](pr-8b-usage.md)). The usage pages and the prompts (behind
     "Advanced") moved under `/settings/ai` (7b already moved the categorization page), with redirects from the old
     paths. Needs 7b.
     A super admin sees each household's month per feature and model, on the operator's keys only, and
     the Households menu entry is hidden with one household (calls by @josh-sanders, 2026-12-17).
     *What a user gets:* everything AI is under one settings section, and an admin sees what each
     feature used and cost.
     *Done when:* usage is grouped by call, with its attempts inside; costs are attributed to a
     feature and a family; old bookmarks redirect.
9. **Pin `ruby_llm`.** The Gemfile names one exact version, and the AI guide names who reviews an
   upgrade (@josh-sanders). Needs 8b.
   *Done when:* a `bundle update` can't change the version, and the guide says who reviews a change.
10. **The docs.** Every AI setup in Sure's own docs starts from the settings pages or the AI config file; the
    old variables are one reference table and an upgrade page. The compose examples mount a fully commented AI config
    file, with `AI_CONFIG` left off, so the pages stay editable and an operator sees the whole file. Adds the upgrade
    page and the generated presets table. docs.sure.am, the wiki and the Render templates are separate repos, so each
    gets an issue (calls by @josh-sanders, 2026-12-17). Needs 9. Plan: [`pr-10-docs.md`](pr-10-docs.md).
    *Done when:* no doc in the repo teaches an AI variable as the way to set up AI, and CI fails when the presets
    table or the commented config file falls behind the code.
11. **The developer tools.** The end-to-end tests, the evals and their CI jobs load AI config files
    instead of the deprecated variables. One end-to-end test keeps that path covered. The
    release-tag live evals run in `ai-live.yml` (§17), and `llm-evals.yml` is gone. The developer
    guides' own fixes went on PR 10 (calls by @josh-sanders, 2026-12-18). Needs 10. Plan:
    [`pr-11-dev-tooling.md`](pr-11-dev-tooling.md).
    *Done when:* no developer tool sets AI up through the deprecated variables except that one
    test, and the tag's live evals run.

   This was "Allowed endpoints and the member switch", from before 7a–7e existed. Its other parts
   went where they belong (calls by @josh-sanders, 2026-12-17): the member switch to 7d, and the
   endpoint checkboxes dropped, because family routes (7c) already decide where data goes (section 6).

**Still open** (2026-12-17, from comparing this document with 8b's code):

| Not built yet | Section | Where it goes |
|---|---|---|
| Approval before a destructive chat action (6c), and parallel reads | 8.4 | #6574 under #6277: its own PR on `main` after the stack and #5708 land. Meanwhile 6a runs a round's tools one at a time (call by @josh-sanders, 2026-12-17) |
| The generated presets table, checked in CI. The routing table is built and checked; the jobs and queues table is dropped, as three rows already in the guide (call by @josh-sanders, 2026-12-17) | 19 | PR 10 |
| One upgrade page per release. Upgrade notes are in `docs/hosting/ai.md` today | 19 | PR 10 |

**RubyLLM spike criteria.** RubyLLM is adopted under `Ai::Transport::*` only if every item holds
or has a small fix. Whatever the result, Sure still owns the router, consent, the JSON-mode policy
and failover. All held (the report gives each one's evidence); three needed a small fix: the URL
normaliser, `<think>` stripping, and the Responses path, where vector stores stay on
`ruby-openai`.

- Models missing from RubyLLM's registry still work (`assume_model_exists`).
- One URL normaliser handles `/v1` for every compatible server.
- Prompts, outputs and each tool-loop step reach Langfuse.
- Tool loops stay under `Ai::Conversation`'s bounds (section 5.5), not the gem's own loop.
- The default retries and timeout are overridden by the endpoint's settings.
- LM Studio's rejection of strict schemas and the `auto` JSON-mode fallback still work.
- Anthropic models that reject a forced tool still return structured output (#4513).
- `<think>` blocks are stripped.
- Tool calls stream on Ollama, llama.cpp and LM Studio.
- Gemini thought signatures survive gateways.
- Every client honours the resolved proxy.
- Every error maps onto `Ai::Error`.
- The Responses API and vector stores work through it, or the `responses_api` path stays
  hand-written.
- Report lines removed for `bill_setup` against the hand-written version.

Pin the version when PR 9 lands, and name a maintainer for the dependency: the gem has fast
major versions and mostly one maintainer.

**Measure** after PR 4: chat time-to-first-token while background AI work runs, using Sidekiq
queue latency and the model server's queue depth (for llama.cpp, its Prometheus metrics).

**Docs that ship with the work:**

- **Upgrade guide.** One page per release lists its breaking changes and what an operator or
  family admin does about each.
- **Contributor guide.** `docs/llm-guides/ai-pipeline.md`, linked from `AGENTS.md`: add an AI
  feature, add a preset, add a capability, add a feature to consent and the manifest. The
  `Sure/NoAiEnv` message links here.
- **Generated tables, checked in CI**: routing and manifest (from `Ai::Routes::MATRIX`), presets
  and their models (from `config/ai/presets`), jobs and queues (from the code). CI fails when a
  table is stale and names the command that regenerates it.
- **Release notes** for what users see: Enhance merchants appears on Anthropic-only installs;
  chat is hidden when no model in its route can do tools; bill AI depends on its own consent, not
  on chat; turning chat off leaves other features on; Anthropic batches are token-sliced;
  smart-fill and smart-configure are asynchronous; Anthropic goes through the proxy; consent is
  two-level; the "AI unavailable" notice appears; chat says when it failed over or escalated to
  another model; with more than one AI thread, each local model host takes as many calls at once as its
  server has slots, chat first; a family can use its own key for a cloud endpoint, add its own
  models and customise each feature's route, and its calls on that key never move to the instance
  key; optional monthly limits per endpoint, per family and on a family's own keys stop paid
  models only; a chat answer
  can be stopped; PDF import offers "Read as" (Auto, PDF, Images, OCR, Text), reads every page
  instead of the first five, and offers an extraction that fails its checks for review with the
  failed checks shown; the usage page opens each call to show its requests.

## 20. Not in scope

Each line here is a product decision, and like every other one it stays open to evidence. The
spike's decisions register already has evidence on some: RubyLLM's MCP client worked against
Sure's own `/mcp` (for the MCP lines), and RubyLLM's Rails persistence was compared with Sure's
chat tables (for the chat storage line).

- Changing any feature's prompts or models (call by @josh-sanders during development of PR #4440): section 8.3 keeps every one of today's prompts
  word for word. That includes chat's, whose size is what a local model spends most of a cold chat
  on: 14,593 tokens before the first word, 304 s cold and 2 s warm on one CPU server (2026-11-25).
  Sending a chat fewer tools would shorten it, and is a prompt change of its own.
- The Ruby ML engines' internals, and the classifier settings page.
- Suggestions instead of AI locks, and rule ordering (phases or an enrichment pipeline).
- Rules that run only after an AI rule. The rule runner can add this later as its own PR,
  triggering the dependent rule from the generation completion hook (section 8.1).
- Family-owned endpoints (the rest of #3037: a household adding its own base URL). A family's own
  key, models and routes on the instance's endpoints, and spending limits on both kinds of key,
  are in scope (section 4.2, call by @josh-sanders, 2026-12-12). Family-owned endpoints would need protection against a family admin
  pointing a base URL at internal services.
- Keeping a member's private accounts out of background AI processing (section 6).
- An `ai_calls` table replacing `llm_usages`.
- What Langfuse traces contain.
- The MCP server: renames, a tool catalog shared with chat, `read_only?` and scopes, a family
  switch, and an asynchronous `import_bank_statement` with `get_import_status` and streaming for
  long tool calls. They're a separate proposal; only moving MCP's AI calls off the web thread is
  here (section 14). #4628 now tracks the scopes and annotations: `mcp:read` beside
  `mcp:read_write`, every tool classified, and `readOnlyHint`/`destructiveHint` derived from it.
- Product features from PR #4440's user review.
- New providers beyond presets, and model discovery (#3694). They become presets, model columns or
  transport options. Reasoning effort (#3605) is in scope for the `compatible` transport
  (section 4.2); mapping it onto Anthropic's thinking settings is a later transport option.
- Replacing Langfuse, Sidekiq or rails-settings-cached.
- Chat storage is decided: RubyLLM's persisted chat (`acts_as_chat` / `acts_as_message` on
  Sure's own `chats`/`messages`), not Sure's claim. **Call by @josh-sanders during development
  of PR #4440**, on the evidence of the part-5 spike
  ([`chat-storage-spike-report.md`](chat-storage-spike-report.md)): all four claim cases pass on
  2.2.0, double-clicked approvals are one decision and one tool run (Sure's claim cannot express
  that), a mid-turn message joins the running turn rather than waiting, and cross-process cancel
  works. It migrates the data the mobile API reads (#4421, additive) and moves tool rounds
  (#4133) with it; the `provider_state` column no longer exists (section 5.5). Sure's own claim
  (section 8.4, before the call) is not built.

## 21. References

The other documents in `docs/proposals/v0.8/` are the evidence this plan draws on:

| File | What it is |
|---|---|
| [`rubyllm-spike-report.md`](rubyllm-spike-report.md) | PR 1's result: every criterion in section 19 with its evidence, and the decisions register |
| [`rubyllm-spike-prompt.md`](rubyllm-spike-prompt.md) | The brief the spike ran from |
| [`chat-storage-spike-report.md`](chat-storage-spike-report.md) | Item 5's spike: RubyLLM 2.2's persisted chat answers the four claim cases; decides PR 6's storage |
| [`00-ai-ml-block-diagram.md`](00-ai-ml-block-diagram.md) | One diagram of today's AI and ML blocks |
| [`01-ai-ml-workflow-map.md`](01-ai-ml-workflow-map.md) | Every workflow that calls an LLM, Jev, embeddings or Ruby ML today (W1–W24) |
| [`02-ai-architecture-review.md`](02-ai-architecture-review.md) | Today's pipeline reviewed from the Rails and agent-contribution angles |
| [`03-ai-user-perspective-review.md`](03-ai-user-perspective-review.md) | The same workflows from the user's side (U1–U24) |
| [`04-rubyllm-thought-experiment.md`](04-rubyllm-thought-experiment.md) | The question the spike answered |
| [`05-ai-breaking-change-option.md`](05-ai-breaking-change-option.md) | The refactor with breaking changes allowed, the menu this plan picked from |
| [`06-ai-file-split-review.md`](06-ai-file-split-review.md) | Merge hotspots and files to split |
| [`chatwoot-rubyllm-lessons-learned.md`](chatwoot-rubyllm-lessons-learned.md) | Chatwoot's move to RubyLLM |
| [`pr-2a-transports-and-instrumentation.md`](pr-2a-transports-and-instrumentation.md) | PR 2a's implementation plan (#4773), and the RubyLLM commits since 2.1.1 that matter for 2.2 |
| [`pr-2b-routing-and-consent.md`](pr-2b-routing-and-consent.md) | PR 2b's implementation plan (#4774), and the agreement test's setups |
| [`pr-2c-generations.md`](pr-2c-generations.md) | PR 2c's implementation plan (#4775), with the JSON policy, prompt folders and batches |
| [`ai-generation-windowing.md`](ai-generation-windowing.md) | #5077 follow-up to 2c: why generation runs are O(N²/B), Continuable and Workbench compared, and windowed requesters with a run snapshot as the fix |
| [`pr-2d-jev-and-shadow-runs.md`](pr-2d-jev-and-shadow-runs.md) | PR 2d's implementation plan (#4765): the Jev transport, judgements and shadow runs |
| [`pr-2e-documents.md`](pr-2e-documents.md) | PR 2e's implementation plan (#4771, after 2d and #3422): attachments, `embed`, `ocr`, PDF reading with its checks, and the vector store fixes |
| [`pr-2f-release-e2e.md`](pr-2f-release-e2e.md) | PR 2f's release e2e plan (#4892): the AI features end to end on free live models on every `v*` tag |
| [`pr-3-off-the-web-thread.md`](pr-3-off-the-web-thread.md) | PR 3's implementation plan, in four parts (3a–3d): smart-fill, smart-configure, document indexing, probes and the MCP AI tools in jobs, cancellation, and capsule-only enforcement |
| [`pr-4-sequencer.md`](pr-4-sequencer.md) | PR 4's implementation plan, merged between 3a and 3b: three lane queues, the `ai_chat` capsule, one gate per local host with interrupts, and #4444's typing hold in the gate |
| [`shared-document-reading.md`](shared-document-reading.md) | Two layers on 4c: `DocumentFile` (page images, text layer, image cleaning, outside `Ai::`), then the PDF reading shared by statements and receipts, with images, a page cap, `route_of: :extract_pdf` and the way that last worked |
| [`pr-7a-eval-follow-up.md`](pr-7a-eval-follow-up.md) | The #6330 follow-up on top of 7a: eval runs that measured an outage fail as one, the eval runs the route's prompt, `EVAL_BASELINE`, and the `ai-live` label (#6350) |
| [`stack-sequencer-off-the-web-thread.md`](stack-sequencer-off-the-web-thread.md) | After #5504: one stack (the outbox and PR 4 as 4a–4c) and five feature PRs (3b–3d), their branches, what changed since their plans, and the lessons from Workbench's code |

**Terms this plan defines**, for readers and coding agents:

- **Endpoint, model, route entry:** `AiEndpoint` (one server, key and protocol), `AiModel` (a
  model on it), `AiRoute` (one entry in a feature's ordered model list) (section 4.2).
- **Feature key:** a key in `Ai::Routes::MATRIX`, such as `categorize` or `chat` (section 5.1).
- **Requester:** the domain class behind a generation feature, which `Ai::GenerationJob` calls
  (section 8.1). Not RubyLLM's usage owner.
- **Lane:** `interactive`, `prompt` or `background`, the priority a call runs at (section 11).
- **Gate:** the limit on concurrent requests to one local host, held inside RubyLLM's
  instrumenter (section 11).
- **Down mark:** a 60-second `Rails.cache` entry for a failed server, key or model (section 5.4).
- **Shadow run:** the same feature on another route, compared and never applied (section 8.2).
- **Preset:** a provider's defaults in `config/ai/presets/*.yml` (section 4.3).
- **A call by @josh-sanders:** a product decision made during development of PR #4440; a proposal for the maintainers, open to evidence like every other decision.
