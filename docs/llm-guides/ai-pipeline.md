# AI pipeline

Sure's AI calls go through thin transports over RubyLLM. The design is in the v0.8 AI plumbing
proposal (#4440, `docs/proposals/v0.8/ai-plumbing-redesign.md` on that branch).

## Transports and instrumentation

```mermaid
flowchart LR
  Caller["Ai::Health::Probe"] --> T["Ai::Transport.for(endpoint)<br/>Compatible | Anthropic"]
  T --> CC["Ai::CallContext.call<br/>usage owner + workflow"]
  CC --> R["RubyLLM.context per endpoint"]
  R --> I["Ai::Transport::Instrumenter<br/>attempt budget"]
  I --> S[("model server")]
  R -. "usage.ruby_llm" .-> U["UsageSubscriber → llm_usages"]
  T -. "*.ai" .-> L["Langfuse (content mode)<br/>DebugLogEntry"]
```

**Where things live**

| Concern | File |
|---|---|
| Endpoint and model values a transport takes | `app/models/ai/config/endpoint.rb`, `model.rb` |
| Every HTTP client, the proxy resolver, the base URL rule | `app/models/ai/transport/http.rb` |
| The transports | `app/models/ai/transport/{base,compatible,anthropic,ruby_llm_adapter}.rb` |
| Errors | `app/models/ai/error.rb` |
| Token counts and cost | `app/models/ai/tokens.rb` |
| Usage owner, workflow and attempt budget around a call | `app/models/ai/call_context.rb`, `transport/instrumenter.rb` |
| Usage rows, the debug log, tracing modes, secret scrubbing | `app/models/ai/instrumentation/*` |

**Rules**

- **A transport never reads ENV, `Setting` or ActiveRecord.** It takes an `Ai::Config::Endpoint`
  and an `Ai::Config::Model`, built by its caller.
- **Build clients only in `Ai::Transport::Http`.** It applies the endpoint's timeout and
  headers, TLS options and the proxy. RubyLLM builds its own connections, so its contexts get
  TLS options through the context's `config.ssl` and `Http.ruby_llm_adapter`, a Net::HTTP
  adapter that applies the proxy decision. The contract test fails on `OpenAI::Client.new`,
  `Anthropic::Client.new` or `Faraday.new` anywhere else under `app/models/ai/`.
- **Use RubyLLM's public API only**: `RubyLLM.context`, `Context#chat`/`#embed`,
  `Chat#generate`, the persisted chat (`acts_as_chat`, `acts_as_message`, `complete`,
  `ask_later`, `cancel`), the `with_*` setters, `RubyLLM::Tool`, `RubyLLM.workflow`,
  `RubyLLM.with_owner`, `RubyLLM::OpenTelemetry.enable`. Nothing marked `:nodoc:` outside
  `Ai::RubyLlmInternals`, which holds or lists each use RubyLLM has no public way for, with a
  test in `test/models/ai/ruby_llm_internals_test.rb`.
  `test/architecture/ai_transport_contract_test.rb` lists the surface Sure uses.
- **RubyLLM never retries.** Every context has `max_retries = 0`; `Ai::Transport::Base#attempt`
  retries rate limits, 5xx and timeouts up to the endpoint's `max_retries`. RubyLLM retries
  inside one request with no hook before a retry, so only Sure can stop on a spent balance and
  check the time budget between tries.
- **Raise only `Ai::Error`.** Map client errors in the transport (`mapping_errors`). Mapped
  messages are scrubbed of the endpoint's secrets (`Endpoint#secrets`: the key and long static
  header values) before anything logs them.
- **Wrap every call in `Ai::CallContext.call`.** RubyLLM's `usage.ruby_llm` event then carries
  the family (the usage owner) and the call (the workflow), and `UsageSubscriber` writes one
  `llm_usages` row per request. A failed request's row takes its own error from the
  `request.ruby_llm` event (`Ai::Transport::Instrumenter`). The row for the request that
  answered takes its `finish_reason` from the call's `.ai` event; every other request's stays
  nil, which is what a failure means. A job opens
  `Ai::CallContext.job(correlation_id)` first, with the id from its arguments; the id reaches
  the usage rows, the Langfuse session and the OTel `session.id`.
- **RubyLLM's usage ledger is off; the persisted chat still writes `ruby_llm_usages`.** RubyLLM
  reads those rows to know which endpoint and model wrote each message, and strips one's
  reasoning before another sees it. `llm_usages` stays the usage Sure shows; one-off calls write
  no ledger row (`Ai::RubyLlmInternals.turn_off_usage_ledger`, from
  `config/initializers/ruby_llm.rb`).
- **Sidekiq needs no shutdown hook for chat claims.** Sidekiq stops a running job by raising
  `Sidekiq::Shutdown`, so RubyLLM releases the chat's claim and Sidekiq requeues the job
  (`Ai::ConversationTest`). RubyLLM's `RunClaims.process_exits_by` is for queues that exit
  without running `ensure`.
- **Chat is `converse` on the route's transport.** `Ai::Conversation` answers a turn in
  `ChatResponseJob`: it picks the route (failing over only before the first chunk), runs
  RubyLLM's persisted chat with Sure's tools (`Ai::Conversation::SureTool`), bounds the turn by
  rounds of tools and a deadline, and writes `chats.reply_error` from the `Ai::Error`. Each
  endpoint chats as a RubyLLM provider of its own (`sure_<endpoint name>_<base URL digest>`, the
  first 8 hex characters of the SHA-256 of the normalised URL), so a reloaded chat sent to another
  endpoint, to the same endpoint at a new URL, or to another model, carries none of the first
  one's reasoning (`reasoning`, `reasoning_content`, `reasoning_signature`) or thought signatures.
  A new key or a rename to the same URL keeps the digest. A worker that dies
  mid-turn leaves a claim that lapses within a minute, and `ChatResumeJob` answers the chat
  again: a tool that already ran keeps its result, and one that had started isn't run again
  (the model is told it was interrupted).
- **RubyLLM runs the chat's tool loop; Sure decides what it runs on and when it stops.** One
  `complete` on the persisted chat does the whole turn: the claim, tool calls, saved messages,
  queued messages, cancel and resume. Don't write a tool loop in Sure. Don't add a
  `RubyLLM::Agent` for chat either: the route, family and person decide its model, prompt and tools
  each turn, so the class would hold almost nothing. Before adding to this list, check that RubyLLM
  has no way to do it:

  | Sure does | Because RubyLLM |
  |---|---|
  | Failover between routes (`Ai::Conversation#answer`) | keeps one configuration across `with_fallbacks`; the proxy, timeouts and gate are per endpoint |
  | The turn's deadline (`Ai::Conversation#within_deadline`) | has no limit on a whole turn's time |
  | An answer without tools after the last round (`before_message` in `#run_converse`) | raises `ToolRoundLimitError` instead of asking for one |
  | Leaving old turns out (`Ai::Transport::RubyLlmAdapter#drop_old_turns`) | trims only tool results to fit the window |
  | Tool failures as results (`SureTool`, `Assistant::FunctionToolCaller`) | can't know Sure's rules: no SQL in an error, and a hint for the retry; `/mcp` shares them |
- **Chat's prompt is a folder too.** `Chat#instructions_for(route)` renders
  `app/prompts/chat_system/` through `Ai::Prompt`: `instructions.txt.erb` (which a family's
  override or the route's `prompt:` replaces) and then `context.txt.erb`, the date, currency,
  accounts and categories from `Chat#prompt_locals`. Everything that changes between turns is in
  the context at the end, since a server's prompt cache keys on the prefix. A new household gets
  `app/prompts/chat_intro/`.

**Tests**

- `test/support/ai_test_helper.rb`: `ai_endpoint`, `ai_model`, `with_ai_call_context` and
  `capture_ai_events`.
- A new transport, or a new transport call, passes `ai_transport_contract_test.rb`: every HTTP
  status maps onto `Ai::Error`, retries follow the endpoint, usage counts cached tokens, and the
  proxy is resolved by `Http`.

## Routing and consent

```mermaid
flowchart LR
  Caller["a view, controller, job or tool"] -->|"Ai.available?(feature, family:, user:)"| R["Ai::Router"]
  R --> C["Ai::Config.current<br/>endpoints, models, routes"]
  C --> T[("ai_endpoints, ai_models, ai_routes")]
  R --> M["Ai::Routes::MATRIX<br/>lane, needs, consent, sends"]
  R --> K["Ai::Consent<br/>the user's or the family's"]
  R -->|"Ai::Plan or Ai::Availability(reason)"| Caller
```

**Where things live**

| Concern | File |
|---|---|
| The routing table: each feature's lane, needs, consent level and data sent | `app/models/ai/routes.rb`, descriptions in `config/locales/models/ai/en.yml` |
| What may run for a feature, family and user, or why not | `app/models/ai/router.rb`, `ai.rb` (`Ai.available?`, `Ai.availability`, `Ai.plan`) |
| Consent | `app/models/ai/consent.rb` |
| The configuration snapshot and its routes | `app/models/ai/config.rb`, `route.rb` |
| The configuration's tables and their validations | `app/models/ai_endpoint.rb`, `ai_model.rb`, `ai_route.rb` |
| Loading a configuration into the tables, its structure and digest | `app/models/ai/config_loader.rb`, `config/structure.rb` |
| The AI config file, presets and `ai:export_config` | `app/models/ai/config_file.rb`, `preset.rb` (`config/ai/presets/`), `config_export.rb` |
| The deprecated AI ENV and `Setting` fields, built into a configuration | `app/models/ai/legacy_env_config.rb` |
| The controller guard | `app/controllers/concerns/ai_feature_guard.rb` (`requires_ai`) |
| The family's AI settings | `app/models/family/ai_settings.rb` |

**Rules**

- **Ask the router, never a provider.** Show an AI affordance with
  `ai_feature_available?(:feature)` in a view, guard an action with `requires_ai :feature`, and
  check `Ai.available?(:feature, family:, user:)` in a model or job. Don't test
  `Provider::Registry`, `Setting` or `VectorStore` for availability.
- **No AI ENV.** The cop `Sure/NoAiEnv` flags `ENV` reads of AI-looking names outside
  `Ai::ConfigFile` and `Ai::LegacyEnvConfig`; read AI configuration through `Ai::Config` instead,
  and give a new setting a column, a preset field or a config file key. The files on its
  allowlist in `.rubocop.yml` still read ENV; the list only shrinks. `ai_env_names_test` freezes
  the AI variable names read anywhere, views and allowlisted files included: it fails on a new one.
- **No AI clients of your own.** `Sure/AiClientConstruction` flags `OpenAI::Client.new`,
  `Anthropic::Client.new` and `RubyLLM.context` (or `.chat`, `.embed`, `.ocr`) outside
  `app/models/ai/transport/`. Call the route's transport.

**Adding a configuration field.** One instance setting is one field, never a variable:

1. **Choose where it lives.**
   - Something about a connection goes on `Ai::Config::Endpoint`.
   - Something about one model goes on `Ai::Config::Model`.
   - Something about one feature's entry goes in a route (`Ai::Config::Structure::ROUTE_FIELDS`).
   - An instance-wide value goes in `Ai::Config::Structure::SETTINGS`, with an `Ai::Config`
     attribute and a `Setting` field the loader writes.
2. **Add it to the table.** Add the column in a migration and hand-edit `db/schema.rb`. Read it
   in `AiEndpoint#to_config`, `AiModel#to_config` or `AiRoute#to_config`, or in
   `Ai::Config.from_tables` for a setting.
3. **Give it a default** in the value object. If a provider has its own default, set it in that
   provider's preset in `config/ai/presets/*.yml`.
4. **Write the export.** `Ai::ConfigExport` leaves out a field equal to its default or to the
   preset's value. A secret becomes a `${VAR}` placeholder.
5. **Map the deprecated input, if one exists.** If an old variable or `Setting` already holds the
   value, map it in `Ai::LegacyEnvConfig`. Don't add new inputs there.
6. **Test it.** Give the field a non-default value in `test/architecture/ai_config_fields_test.rb`,
   which fails until it survives the tables and `ai:export_config`.
7. **Show it on the pages.** Add the field to its form under `app/views/settings/ai/` and permit
   it in that controller; the pages read `Ai::Config` and the tables only (`ai_settings_views_test`).
8. **Document it.** Add it, commented, to `config/ai.example.yml` with a line saying what it does
   (`ai_config_example_test` fails until every field is there), and to `docs/hosting/ai.md`.

**Adding a preset.** A provider is one YAML file in `config/ai/presets/`, with no Ruby:

1. **Copy the closest preset.** Set `name`, `protocol`, `base_url` (none for a URL the operator
   always gives), `location` and any endpoint field the provider needs, such as `timeout_seconds`.
2. **List its models**, or leave `models` out for a server whose models the operator adds.
   `model_defaults` fills what each model, and each model an operator adds, leaves out; declare
   only capabilities the provider documents.
3. **Give it routes** in `default_routes` if the UI should start an admin with them.
4. **Add what it needs beyond the fields:** `schema_dialect` (`Ai::Schema::Dialect`), `pdf_limits`,
   `context_probe` (`Ai::ServerInfo`). `Ai::Preset.load_file` refuses an unknown value.
5. **Regenerate the presets table** in `docs/hosting/ai.md` with `bin/rails ai:presets_doc`;
   `ai_routing_matrix_test` fails when it's stale. Add a short provider note beside it if the
   provider has a quirk an operator must know.

**Adding a capability.** A capability is a fact about a model that decides which features it can
serve:

1. **Add it to `Ai::Config::Model::CAPABILITIES`**, with its label and description under
   `settings.ai.capabilities` and `settings.ai.capability_help` in
   `config/locales/views/settings/ai/en.yml`.
2. **Map RubyLLM's name for it**, if the registry has one, in `Ai::ModelRegistry`, so a household's
   added models get it from the registry.
3. **Require it** in the `needs:` of the features that use it in `Ai::Routes::MATRIX`, then
   regenerate the routing table (`bin/rails ai:routes_doc`).
4. **Check it**, if a small made-up request can show the model has it: add it to
   `Ai::Health::Probe::CAPABILITIES` with its check. Otherwise the provider's page shows it as declared.
5. **Declare it** in the presets whose models have it, and add it to a model in
   `config/ai.example.yml`'s comment that lists capabilities.
- **A new feature is a row in `Ai::Routes::MATRIX`**, with `sends:` keys described in
  `config/locales/models/ai/en.yml`, and its key is permanent once released. Regenerate the table
  below with `bin/rails ai:routes_doc`; `ai_routing_matrix_test` fails when it's stale.
- **Consent** has two levels. Every feature needs its row on the family's AI features page
  (`Family#ai_consented?(key)`, stored in `families.ai_consents` with the `sends` the admin saw);
  a release that makes a row send more gives `consent_outdated` until an admin reviews it. A
  `user` feature then also needs the person's own AI switch (`users.ai_enabled`). Uploading a PDF
  for import is itself the request, so `extract_pdf`, and `embed` asked with no user (the upload's
  search copy), need no switch. A background run without the family's consent fails with
  `no_family_consent` (the generation raises `Ai::Error::Unavailable`), so a rule run says why it
  changed nothing.
- **Adding a feature to consent:** put it under an existing row with `consent_as:`, or give it a
  new key and add that key to `Ai::Routes::CONSENT_ROWS` with `ai.consent_rows.*` and the page's
  `settings.ai.features.about.*` and `sends.*` texts (`ai_consent_test` checks every feature has a row,
  and `features_controller_test` that each `sends` sentence covers the matrix). A background row also
  needs its rule action in `Family::AiSettings::AI_RULE_ACTIONS`, or turning it on runs nothing.
  Adding a `sends:` key to an existing row pauses it for every family until an admin reviews it,
  so say so in the release notes.
- **A spending limit is a routing rule.** `Ai::Spend` sums `llm_usages.estimated_cost` for each
  capped endpoint since the start of the UTC month; the router drops a capped endpoint's paid
  entries (`Ai::Route#paid?`: anything but an explicit $0 price) and resolves
  `:cost_cap_reached` only when nothing runnable is left, with an `Ai::Spend::Limit` as the
  availability's `detail`. An endpoint without a limit costs no query. With a family, the
  router reads the family's routes (`Family::AiSettings#ai_routes_for`), which put the family's
  own key on an entry's endpoint where it holds one. `Ai::Config#family_key?` tells the two keys
  apart: an operator-key entry meets the endpoint limit and the operator's limit for the family,
  an own-key entry the family's own limit, and `llm_usages.family_key` records which it was.
- **An AI tool declares its feature** (`ai_feature :extract_pdf` on an `Assistant::Function`), so
  chat and MCP list it only while the feature is available.
- **Every process reads one configuration from the tables.** An AI worker writes them at boot
  from `AI_CONFIG` or the deprecated ENV (`Ai::ConfigFile.boot!`); under the `ui` source boot
  only adopts the rows, and the `/settings/ai` pages write them in the web through
  `Ai::ConfigEdit`, which refuses unless the source is `ui`, holds the loader's lock and
  refreshes the digest. Each write bumps a
  stamp in `Ai::SharedState`, and a process rebuilds its snapshot when the stamp it reads at the
  start of a request or job has changed. `Ai::ConfigLoader.load!` skips a structure whose digest
  matches the loaded one, so restarting workers writes nothing.

```mermaid
flowchart LR
  F["AI_CONFIG file"] -->|"Ai::ConfigFile, worker boot"| L("Ai::ConfigLoader.load!")
  E["deprecated ENV"] -->|"Ai::LegacyEnvConfig, worker boot"| L
  L -->|"advisory lock, upsert, source, digest"| T[("ai_* tables")]
  W["/settings/ai pages"] -->|"Ai::ConfigEdit, under the ui source"| T
  L --> S["Ai::SharedState stamp"]
  T --> C["Ai::Config.current, per process"]
  S --> C
  C -->|"the route's model"| P["Ai::Config::Model#cost_for, per request"]
```

- **Tests read the fixtures.** `test/fixtures/ai_endpoints.yml`, `ai_models.yml` and
  `ai_routes.yml` are every test's configuration (`AiTestHelper.test_config`); `use_ai_routes`,
  `use_ai_model_settings` and `use_no_ai` override it in memory for one test.

<!-- ai:routes_doc -->
| Feature | Lane | Needs | Consent row | Sends |
|---|---|---|---|---|
| `chat` | interactive | tools, streaming | Chat (user) | Your chat messages; The financial data the assistant looks up to answer; The text of statements stored in your vault |
| `bill_setup` | interactive | structured_output | Bills (user) | Transaction dates; Transaction amounts; Transaction names; Your category names; The bill's current settings |
| `extract_pdf` | prompt | generation: structured_output; ocr: ocr | PDF import (user) | The document you upload |
| `embed` | prompt | embedding | Documents (user) | Text chunks of your stored documents, to an embedding model |
| `search_documents` | interactive | embedding | Documents (user) | Your search text |
| `categorize` | background | generation: structured_output; judgement: judge | Categories (family) | Transaction names; Transaction notes; Transaction amounts; Whether each transaction is income or an expense; Merchant names; Your category names |
| `shadow_categorize` | background | generation: structured_output; judgement: judge | Categories (shadow runs) (family) | Transaction names; Transaction notes; Transaction amounts; Whether each transaction is income or an expense; Merchant names; Your category names |
| `detect_merchants` | background | structured_output | Merchants (family) | Transaction names; Transaction notes; Transaction amounts; Whether each transaction is income or an expense; Merchant names |
| `enhance_merchants` | background | structured_output | Merchants (family) | Merchant names |
<!-- /ai:routes_doc -->

**Tests**

- `use_ai_routes(categorize: %w[gpu/qwen3-8b openai/gpt-4.1-mini])` routes the rest of the test
  through the test setup (`AiTestHelper.test_config`), the named features' routes replaced;
  `use_no_ai` configures nothing.
- `test/architecture/ai_agreement_test.rb` asks every entry point in each setup the provider code
  supports (`test/support/ai_legacy_setups.rb`) and fails when one disagrees with the router.
- `ai_config_test.rb` checks that the deprecated ENV path routes each feature to the provider and
  model the provider code uses; `ai_feature_guard_test.rb` that every action starting an AI feature
  declares `requires_ai`.

## Capsule: model calls run in jobs

Every model call—`generate`, `judge`, `embed`, `ocr` and `probe`—runs inside a job on a queue from
`Ai::Routes.queue_for`, which only the worker's AI capsules poll. No model call holds a Puma
thread, and none skips the queue that puts chat first. `ApplicationJob` marks a job as inside the
capsule from its queue name; the mark is fiber storage, so threads a job starts (Jev's parallel
requests) inherit it. A job calls a route's transport directly; a web request asks a job to do it.

**Rules**

- **Add an AI job, not a call on the web thread.** A feature's domain requester (`Ai::Requester`)
  supplies `ai_generation`, `apply_ai`, `ai_finished` and `ai_failed` to `Ai::GenerationJob`; start
  it with `Ai::GenerationRun.enqueue(:feature, family:, ids:)`. An `Assistant::Function` that needs
  a model declares `self.ai_feature = :feature`, and `tools/call` hands it to `Ai::ToolJob.run`, which
  writes the answer to `Ai::SharedState` for the web to poll instead of holding a thread. Health
  checks use `Ai::ProbeJob`. Never widen a cop allowlist to make a violation go away: move the call
  into the right job.
- **`Ai::Capsule.check!` is the guard.** Every public transport method calls it first. In
  development and test it raises `Ai::Capsule::Violation` outside a job or capsule; in production
  it is a no-op, since a call that slipped through is slow, not incorrect. The fault is a bug, not
  an `Ai::Error`, so generation failover doesn't rescue it. `test/support/ai_test_helper.rb`'s
  `FakeTransport` overrides only the private `run_*` methods, so stubbed calls are checked too.
- **Tests that call the plumbing directly opt in.** `ai_capsule!` on an `ActiveSupport::TestCase`
  class enters the capsule for every test in it; `with_ai_capsule { ... }` marks a single call. The
  test helper restores the previous mark in teardown, so a one-call helper still works in a class
  that opted in. A transport call from a controller, a `RuleJob` or a default-queue job fails:
  `test/architecture/ai_capsule_only_test.rb` checks the boundary and
  `test/architecture/ai_completion_hook_test.rb` checks that the requester hears each applied batch
  once and the run's end once.
- **Only evals call a model outside a job**, from the command line. `Eval::GenerationClient` and
  `lib/tasks/evals.rake` wrap those runs in `Ai::Capsule.outside { ... }`. The cop
  `Sure/AiOutsideCapsule` flags that call anywhere except `app/models/eval/**` and
  `lib/tasks/evals.rake`, and flags setting the mark any other way (`within`, `enter`, `leave`,
  `mark`, or writing `Fiber[:ai_capsule]`) everywhere but `Ai::Capsule` and, for `within`,
  `ApplicationJob`. Its test keeps both allowlists to those paths and checks they still need
  them. The console can use the same block deliberately.

## Generations

Every structured-output feature (categorization, merchant detection and enhancement, bill setup)
is one small `Ai::Generation` file, a prompt folder and a domain requester. Jobs, failover and
parsing are the plumbing's.

```mermaid
flowchart LR
  D["requester<br/>Family::AutoCategorizer, …"] -->|"Ai::GenerationJob(feature, ids)"| G["Ai::Generation#call(batches: 1)"]
  G --> P["Ai::Prompt<br/>app/prompts/&lt;name&gt;/"]
  G --> B["Ai::Batch<br/>batch_size + tokens"]
  G --> T["route.transport.generate"]
  T --> S["Ai::Schema<br/>coerce"]
  S --> D
```

**Where things live**

| Concern | File |
|---|---|
| A feature's declaration: key, prompt, schema, batching | `app/models/ai/generations/*.rb`, on `app/models/ai/generation.rb` |
| Its prompts, one folder per variant | `app/prompts/<name>/instructions.txt.erb` and `input.txt.erb` (chat's: `context.txt.erb` instead of an input) |
| The domain side: what to send, how to apply the answer | the requester, e.g. `app/models/family/auto_categorizer.rb` (`Ai::Requester`) |
| The one job | `app/jobs/ai/generation_job.rb` |
| JSON modes and tolerant parsing | `app/models/ai/transport/json_mode.rb`, `base.rb` |
| Coercion | `app/models/ai/schema.rb` |
| Batches and splitting | `app/models/ai/batch.rb`, `generation.rb` |
| Down marks | `app/models/ai/down_marks.rb` |

**Adding a generation feature**

1. Add its row to `Ai::Routes::MATRIX` (see above).
2. Write `app/models/ai/generations/<name>.rb`: `feature`, `prompt`, `schema` (a constant or a
   method, valid in OpenAI's strict mode), and for a list `batch`, `merge … by:`, `required` and
   `blank_item`. `prompt_locals` gives the templates their data.
3. Write the prompt folder. ERB runs as RubyLLM renders it, where `-%>` trims the newline after a
   tag, so check the rendered text; shared parts go in `app/prompts/shared/_<name>.txt.erb`.
4. Make a domain class its requester (`include Ai::Requester`, `ai_feature :key`,
   `from_ai_job`, `ai_generation`, `apply_ai`, `ai_finished`, `ai_failed`) and list it in
   `Ai::Requesters`. Start it with `Ai::GenerationRun.enqueue(:key, family:, ids:)`.
5. Add `test/models/ai/generations/<name>_test.rb`; `ai_routing_matrix_test` and
   `ai_schemas_test` check the rest.

**Rules**

- **One schema, every transport.** The schema goes through RubyLLM's `with_schema`: a strict
  `response_format` on chat completions and the Responses API, native structured output on
  Anthropic. Anthropic refuses numeric limits (`minimum`, `maximum`), so its transport moves them
  into the field's description; `Ai::Schema` still enforces them on the answer.
- **JSON modes** apply to chat-completions servers: `auto` walks strict, json_object, none, moving
  on when the answer doesn't parse or, for a list, when more than half the items are blank; an
  explicit mode stays. A 400 about the JSON mode or the reasoning effort, or any 400 to a request that sent an effort,
  retries once in `none` without the effort; any other 400 ends the call.
- **Overflow splits, invalid output escalates, then bisects.** `ContextTooLong` or an answer cut
  at the output limit halves the batch on the same route; `InvalidOutput` moves what wasn't answered
  to the next route, and when no route answers it the batch is halved on the route that found it unusable (`BISECT_DEPTH`, twice) to
  find the transactions that break it. A route takes at most its own `batch_size`, so a fallback
  with a smaller one gets the batch in pieces. Items still unanswered are skipped and logged
  (`ai_generation` debug entries, ids only), and the run goes on, unless no batch in the run
  has been answered yet and the answers were unusable on every route. A
  timeout, 5xx, 429, refused connection, bad key or missing model marks the smallest broken thing
  down for 60 seconds and moves on, keeping what was answered; items left when a route failed
  over or was down go to a later job instead of being skipped. When no route answered, a failure
  that passes (a timeout, an outage) retries the job, and one that needs a fix (a bad key, no
  credit, a missing model) ends the run on it, so the requester hears why.
- **Rule runs get one job per AI action.** The rule action counts the transactions onto
  `RuleRun#transactions_awaiting_ai` and starts one `Ai::GenerationRun` with every id; the
  requester reports each batch (`RuleRun#ai_handled!`) and completes the run once.
  `GET /api/v1/rule_runs/:id/progress` lets a client watch the count reach 0.
- **Runs are an outbox.** A run keeps its next step's job in `next_job` from the transaction that
  creates the run (with the rule run's count) or commits the step before, until the step
  commits; the job is queued after that commit. `next_job["job_id"]` names the job that owns
  the step: any other copy stops when it loads the run, before calling the model. A step the
  queue refused or lost, or whose job died, is queued again by `Ai::GenerationDeliveryJob` as a
  new owner once no job has touched the run for an hour, then after 2, 4, 8 … more hours. A job
  that was only waiting in the queue costs a few no-op copies. A run no job touches for a week
  is given up by `Ai::GenerationRun.sweep`, so the requester hears
  `Ai::GenerationJob::Undelivered`. Nothing counted is ever given back.
- **Each lane has a queue, named only in `Ai::Routes`.** `Ai::Routes::QUEUES` maps interactive,
  prompt and background to `ai_interactive`, `ai_prompt` and `ai_background`; a job picks its
  queue with `queue_as { Ai::Routes.queue_for(:feature) }`, never a name (`ai_lane_test`).
  Interactive work runs in the worker's `ai_chat` capsule, the rest in `ai`, whose queues weigh
  the same so prompt and background take turns; `Setting.ai_local_chat_first` (off by
  default, for one household on a local model) puts them in lane order (`Ai::LaneFetch`). `ai`
  drains the old `ai_high_priority` and `ai_low_priority` (`Ai::Routes::LEGACY_QUEUES`) for
  one release. `ApplicationJob` runs each job in its queue's lane (`Ai::Sequencer.lane`, fiber
  storage, so Jev's threads share it); evals and the console choose one with
  `Ai::Sequencer.with_lane(:prompt) { }`, and a call outside any lane counts as interactive.
- **MCP's AI tools run in `Ai::ToolJob`.** Add `self.ai_feature = :feature` to an
  `Assistant::Function` (and, unless it has a non-AI fallback, leave it out of
  `Assistant::ALWAYS_LISTED_FUNCTION_CLASSES`), and give it a wait and a busy message in
  `Ai::ToolJob::TIMEOUTS` and `BUSY_MESSAGES`. `tools/call` routes it through `Ai::ToolJob.run`
  when the feature is available, on the feature's lane. The job rechecks the user's authorized
  function list, runs as that user, and writes the answer to `Ai::SharedState` for the web to
  poll. Chat keeps calling its tools inline inside its own job.
- **Down marks are in `Ai::SharedState`**, so the web and every worker see them. When it can't be
  read, nothing counts as down. The router never looks at them; `Ai::FeatureStatus` does, for pages.
- **Down marks wait only for jobs.** When every route is marked down (`Ai::DownMarks`), a call in
  the interactive lane, where someone waits, tries the routes anyway; prompt and background jobs
  fail at once with `Ai::Error::MarkedDown`, which `Ai::GenerationJob` waits out without spending
  a try. Marks are written in every lane, and a marked route is skipped while another is up.
- **With `Setting.ai_local_chat_first`, each local model host has a gate.** Off (the default),
  `Ai::Sequencer.gate_for` returns nil and a local server queues requests itself. On, every
  request to a local endpoint holds a place at its host's `Ai::Gate` while it runs
  (`Ai::Transport::Instrumenter`). There's one gate per host in each process, shared by the
  servers on its ports, with as many places as the smallest of them has slots: llama.cpp's
  `total_slots` (`GET /props`), else `parallel_requests`, else 1. Interactive requests wait first
  and interrupt the lowest running lane by shutting its socket (`ProxyNetHttp` reports each
  request's connection); prompt requests wait; background requests raise `Ai::Error::Busy` (a
  local Jev batch only before its first answer, then it waits), and `ApplicationJob` runs the job
  again in 5 to 15 seconds (`retry_on`, uncapped; a generation step stays in `next_job`). The
  interrupted request raises `Ai::Gate::Interrupted` (its usage row is `cancelled`) and the
  transport's `attempt` sends it again as `Ai::Error::Preempted`: not a try, a down mark or a
  failover. After `Ai::Gate::MAX_INTERRUPTS` (2) it's sent `Ai::Gate.uninterruptible`, so it
  ends. Only a connection error after its socket was shut is the interrupt (`Holder#cut?`). The
  socket code is `Ai::Transport::Cutoff`, which a chat turn also uses under this setting: a Stop
  or the deadline shuts the turn's connection (`Ai::Conversation#within_deadline`). Off, a chat
  cancel waits for RubyLLM's next checkpoint (the next chunk), as RubyLLM intends.
  Joining the gate runs under `Thread.handle_interrupt`, so a Timeout or kill can't strand a
  place. A job outside the AI queues that calls a model raises `Ai::Capsule::Violation` in
  development and test; in production it's logged and calls in the prompt lane. Local
  generations stream so the server stops when the socket closes, and check the call's budget on
  each chunk and its cancellation at most once a second (`CANCEL_CHECK_INTERVAL`), so a Stop
  frees the host mid-answer. Time waiting at the gate, and an interrupted request's run, are added to the call's
  deadline. Cloud endpoints have no gate. Gates are per process, and the published state is keyed
  by host, so the setting is for one household with one worker process. Chat holds a place per
  request like every other call, never around a turn, so a tool's own AI call to that host
  doesn't wait for its turn (`ai_nested_call_test`). Tests: `ai_gate_test`,
  `gate_interrupt_test` (real sockets, direct and through a proxy), `ai_transport_local_stream_test`.
- **The typing hold is at the gate.** Typing in the chat box holds the local host of chat's route
  (`ChatReservation`): no new prompt or background request starts there for 60 seconds. A prompt
  request waits, a background one raises `Busy`, and the chat message ends the hold. An external
  assistant's endpoint has no gate and its own calls pass none, so typing to it and its whole turn
  (`Ai::Conversation`) hold new background requests off every local host.
- **The web reads the gate, never a worker's queues.** A worker publishes each gate in use
  (`Ai::Gate::State`: holders, waiters, interruptions, put-off work) to `Ai::SharedState` on every
  change and on its heartbeat. `BackgroundJobHealth.model_gate` reads it, for the typing
  bubble. Only Sidekiq publishes, and one worker should
  serve a local host: two would overwrite each other.
- **No prompt heredocs.** `Sure/NoPromptHeredoc` flags heredocs over ten lines in
  `app/models/ai/**` and controllers.
- **Prompts change only with evals.** `test/architecture/ai_prompts_test.rb` renders each prompt
  folder against its golden text in `test/fixtures/files/ai_prompts/`; a change to the text is its
  own PR, run with the `ai-live` label.

**Tests**

- `stub_ai(:categorize, returns: { categorizations: [...] })` answers the feature's generations
  without HTTP, still running coercion, failover, instrumentation and the requester; it returns
  the requests sent. `raises: Ai::Error::Timeout` fails them; a block answers per request.
- `use_ai_model_settings(batch_size: 2)` changes every model in the test setup for the rest of the test,
  keeping the routes `use_ai_routes` chose; `use_ai_model_settings("gpu/qwen3-8b", batch_size: 2)`
  changes only that one.
- `test/models/ai/live/` replays cassettes with `with_ai_cassette(preset, name)` under
  `test/vcr_cassettes/ai/<preset>/`; record them
  with `RECORD_CASSETTES=1` and the keys in ENV, or run them live with `AI_LIVE=1`.
- `Eval::AnswerCheck` compares a chat answer with its tool results without calling a model: made-up
  figures, the wrong currency, period or account, a missing exchange rate not passed on, and actions
  claimed or taken that shouldn't be. `bin/rails "evals:check_answers[path/to/transcripts.yml]"`
  checks a file in the format of `test/fixtures/files/eval/assistant_answers.yaml`, which holds the
  labelled answers that test the check, including those it gets wrong.
- CI: `ai-evals.yml` runs the eval datasets against recorded answers on any AI change; the
  `ai-live` label, and every `v*` tag, runs the live tests and evals with repository secrets. Its
  OpenAI key is a Vercel AI Gateway key, so the evals run `openai/gpt-6-luna` through
  `https://ai-gateway.vercel.sh/v1` with OpenAI's prompts, and the transport tests through the
  `vercel/` route. Without the key, a PR's comment says the evals were skipped (a fork's PR, which can't be commented on, says so in the job log), and a tag's job
  fails. Each eval job loads an AI config file from `test/support/ai_configs/evals/`.
- End to end: `test/e2e/ai/` drives categorize (Kilo, Jev and a Jev shadow run), merchant
  detection, bill setup, PDF import, documents and a browser chat round-trip through their jobs
  and pages, on free live models configured through AI config files
  (`AiE2eHelper#with_live_ai(setup)` loads `test/support/ai_configs/e2e/<setup>.yml`: Kilo's
  `kilo-auto/free`, OpenCode Zen's free Jev, and for documents Cohere's `embed-v5.0-fast` into
  pgvector on a free trial key, `COHERE_LIVE_API_KEY`). One test categorizes through the
  deprecated AI ENV (`with_legacy_live_ai`) until those variables are removed. The assertions check shape, not
  accuracy. They skip unless `AI_E2E=1`, and the documents leg without the Cohere key;
  `ai-e2e.yml` runs them, and the free legs of `test/models/ai/live/` (Cohere's OCR included), on
  every `v*` tag.

**Evals**

- A run measures the prompt production runs: the installed route's for the feature, or the
  variant for the run's endpoint when no route is installed. `EVAL_PROMPT=<folder>` measures
  another folder in `app/prompts`, such as a candidate prompt or the default one on a gateway.
  Only a live run measures a prompt: a recorded one (`EVAL_RECORDED=1`) matches answers by method
  and URL, so it replays them whatever the prompt. Chat evals build their own instructions and
  refuse `EVAL_PROMPT`.
- A run where more than half the samples failed with an outage error (`Eval::Outage`: the
  `Ai::DownMarks::FAILOVER` classes, or the feature unavailable) is saved as failed, with its
  metrics, and `evals:run` and `evals:ci_regression` print "INFRASTRUCTURE FAILURE!" and exit 1.
  Wrong, unusable or missing answers stay in the accuracy. A sample with no answer says how much
  of its batch the model answered; one the generation never sent, because the endpoint failed
  part-way through the batch, counts as an outage.
- A run asks its samples on one date: `EVAL_REFERENCE_DATE=2026-10-15`, else the day it was created.
  Chat instructions name that date, and no tool description may depend on today's, so the same date
  sends the same chat request in any month. Set it to compare chat runs made on different days. A
  value that isn't a full date stops the run.
- A run records what it measured, and `evals:show_run` prints it:

  | Field | What it holds |
  |---|---|
  | `provider_config["reference_date"]` | the date above |
  | `dataset_version`, `dataset_digest` | the dataset when the run was created. The digest covers every sample's content, and changes when an import edits a sample without a new version |
  | `reasoning_effort` | the effort asked for; nil is the model's default |
  | `reasoning_effort_sent` | the effort on each call's last request: nil when a retry dropped it, or a list such as `low, default` when calls differed |
  | `answering_models` | the models the answers named, which a gateway can route elsewhere than asked; empty when none was named |

  The last three come from each call's `.ai` event (`reasoning_effort`, `answering_models`), so a
  failed run keeps them. Runs from before have none.
- `evals:ci_regression` fails a drop of more than 5 points from `EVAL_BASELINE`, or, without it,
  from the model's last completed run in the database.
- **Which endpoint a run measures.** The eval tasks use the AI config installed in the database
  (`ai:installed_config`); only a database with none loads it, from `AI_CONFIG` (else the
  deprecated ENV). The run uses the installed OpenAI-compatible endpoint that lists
  `EVAL_MODEL`, else the only one.
- A live run through an OpenAI-compatible gateway, here Kilo. Write an AI config file with the
  gateway as its endpoint (as `test/support/ai_configs/evals/kilo.yml` does, with your model, any
  extra headers and `json_mode`), and run it on a fresh eval database, or one whose installed
  endpoint is already the gateway:

  ```sh
  bin/rails 'evals:import_dataset[db/eval_data/merchant_enhancement_golden_v1.yml]'
  AI_CONFIG=tmp/kilo-evals.yml AI_KEY_KILO=... EVAL_DATASET=merchant_enhancement_golden_v1 \
  EVAL_MODEL=<model> EVAL_BASELINE=<trunk's accuracy> bin/rails evals:ci_regression
  ```

  Free models can take minutes per batch. With the default request timeout, every request in a
  92-sample run timed out, so set the endpoint's `timeout_seconds` (600 worked).

## AI health

AI settings show whether each setting works, beside it; System health's AI tab shows workers, recent calls
and diagnostics. Opening either calls no model: `Ai::Health` reads what the workers stored. When a check
finishes, `Ai::ProbeJob` makes open settings pages load `health#show`, which replaces only the results.

| Concern | File |
|---|---|
| What the settings pages and System health show | `app/models/ai/health.rb`, `settings/ai/health/*`, `admin/system_health/ai` |
| One model's checks, stored for 24 hours | `app/models/ai/health/{probe,check,result,report}.rb`, queued by `Ai::ProbeJob` (one job per model) |
| The document store's check | `app/models/ai/health/document_store.rb` |
| Failovers, escalations and unusable answers per model | `app/models/ai/health/rates.rb`, from `llm_usages.metadata` |
| What each feature used and cost per model | `app/models/llm_usage/breakdown.rb`; per household on the operator's keys, `Ai::Spend.breakdown_by_family` |
| Comparison agreement by confidence | `app/models/ai/health/agreement.rb` |
| What each worker loaded at startup, in its Sidekiq labels | `app/models/ai/health/worker.rb` |
| What a server says about itself (slots, context window) | `app/models/ai/server_info.rb` |
| Whether a row of the AI features page works now, and the banner | `app/models/ai/feature_status.rb`, `app/helpers/ai_banner_helper.rb` |
| The text to paste into a bug report | `app/models/ai/diagnostics.rb` |

- **Check with production's calls.** A check goes through `Ai::Transport.for` on the model's own
  endpoint, with `feature: :probe`, which keeps it out of traces and usage.
- **A new capability with a feature behind it gets a check** in `Ai::Health::Probe`, and each failure
  code needs words under `settings.ai.health.failures`.
- **Diagnostics name their fields.** Add a field by hand, and add its secret neighbours to
  `diagnostics_test` with the marker; never print an endpoint, an agent's settings or an error's
  message.
- **Record why a call moved.** Code that tries another route wraps the next call in
  `Ai::CallContext.moved_from(failed_over_from: route)` (or `escalated_from:`), which the rates count.
- **`context_probe:` in a preset** names how to ask that server for its context window
  (`Ai::Preset::CONTEXT_PROBES`).

## Judgements and shadow runs

**Judgements.** A decision model (Jev) answers a feature through an `Ai::Judgement`, which the
feature's generation declares with `judged_by`. The generation's loop builds it on a `judge`
route with the same items, and both return one value shape, so a route list may mix `judge` and
LLM routes. The environment configuration never does: with Jev selected, `categorize` lists only
Jev and the LLM runs as its shadow, so a Jev outage defers the batch rather than sending family
data to a second vendor. `Ai::Transport::Jev#judge` goes through RubyLLM's `typesafe` provider for
TypeSafe-style endpoints (`…/v1/systemone`) and its `openrouter` provider for OpenRouter's
Decisions gateway (`…/alpha/decisions`), fanning a batch out on the endpoint's
`parallel_requests`. See [Adding a judgement](adding-a-judgement.md).

**Shadow runs.** A generation that declares

```ruby
shadow subject: "Transaction",
       compare: ->(value) { value[:categorizations].to_h { [ _1[:transaction_id].to_s, [ category_id_for(_1[:category_name]), _1[:confidence] ] ] } }
```

is sampled after each successful call, for a family that turned the shadow switch on under the
primary's row (its `shadow_<feature>` consent key), at the instance's rate for the feature
(`Setting.ai_shadow_rates`, set beside the shadow route, a share of runs); `Ai::GenerationJob` samples once
the answer is applied, so a retried batch isn't shadowed twice. On a hit, `Ai::Shadow` enqueues
`Ai::ShadowJob` with a fingerprint of the items the call was sent (each item's id and a digest of
it, and a digest of the rest of the input) and the primary's compared answer, never the items:
job arguments sit in Redis and the Sidekiq UI. The job asks the feature's requester to rebuild
those items (`ai_shadow_generation`), leaves out any whose digest no longer matches, skips the run
if the rest of the input changed, and runs them on the `shadow_<feature>` route; its calls are recorded under `shadow_<feature>` and tagged `shadow`, and
its answer goes only to the `compare.ai_shadow` event, which
`Ai::Instrumentation::ComparisonSubscriber` writes to `Ai::Comparison`: one row per item, with the
route that answered that item on each side. Nothing is applied.

| Concern | File |
|---|---|
| The judgement base and categorize's | `app/models/ai/judgement.rb`, `app/models/ai/judgements/` |
| The Jev transport | `app/models/ai/transport/jev.rb` |
| Sampling and the job | `app/models/ai/shadow.rb`, `app/jobs/ai/shadow_job.rb` |
| Comparisons | `app/models/ai/comparison.rb`, `app/models/ai/instrumentation/comparison_subscriber.rb` |
| The deprecated Jev settings | `app/models/ai/legacy_env_config/jev.rb` |

**Rules**

- `compare` maps a value to `{ item id => [value, confidence] }` with ids, not names, so renamed
  categories still compare. An item both sides answered agrees when the values match (a shared
  abstention included); an item only one side answered never agrees.
- Only `ComparisonSubscriber` writes `Ai::Comparison`, and a shadow answer is never written to
  the item (`test/architecture/ai_shadow_test.rb`).
- `DataCleanerJob` deletes comparisons after 90 days, so the shadow panel's agreement rate covers
  recent results only.
- A shadow job never retries: a failed diagnostic is skipped.

**Tests**

- `stub_ai` answers judge requests by item id (see the judgement guide); a block can tell
  `Ai::Transport::Base::JudgeRequest` from `Request`, and `request.feature` is
  `:shadow_categorize` on a shadow run.
- `perform_enqueued_jobs` around `Ai::GenerationJob.perform_now(:categorize, …)` runs the shadow
  job too (`test/jobs/ai/shadow_job_test.rb`).


## Documents

PDF import and document search on the plumbing: files on `generate`, `transport.embed` and
`transport.ocr`, one input step for every uploaded document (a PDF or a photo), and the vector
stores on `Ai::Embeddings`.

```mermaid
flowchart LR
  J["ProcessPdfJob / import_bank_statement"] --> R["Ai::PdfReading(file:, feature:)<br/>pdf · text · images · ocr"]
  F["a feature's requester<br/>(as_generation, in Ai::GenerationJob)"] --> R
  R --> D["DocumentFile<br/>pages, text layer, cleaned photo"]
  R --> G["ReadPdf / ExtractBankStatement<br/>Ai::Batch over units"]
  R -. ocr .-> O["transport.ocr"]
  G --> T["transport.generate<br/>with attachments"]
  G --> C["checks: reconciles, amounts_in_source, dates_anchored"]
  V["VectorStore::Pgvector"] --> E["Ai::Embeddings<br/>index (embed) · query (search_documents)"]
  E --> TE["transport.embed"]
```

| Concern | File |
|---|---|
| A file on a request | `app/models/ai/attachment.rb`, `Request#attachments` in `transport/base.rb` |
| Embeddings and OCR on the wire | `transport/base.rb` (`embed`, `ocr`), `transport/compatible.rb` |
| The input step: ways of reading, Auto's order, fallback on failed checks | `app/models/ai/pdf_reading.rb`, `pdf_reading/unit.rb`, `pdf_reading/pages.rb` |
| Another feature reading an upload: in a job, and the way that last worked | `pdf_reading/generation.rb`, `pdf_reading/remembered.rb` |
| What a PDF is, and a statement's rows and checks | `app/models/ai/generations/read_pdf.rb`, `extract_bank_statement.rb` |
| A document's pages, text layer and photo cleaning (no AI) | `app/models/document_file.rb`, `document_file/page_images.rb`, `document_file/image_cleaner.rb` |
| Embedding for the vector store | `app/models/ai/embeddings.rb`, `vector_store/pgvector.rb` |
| OpenAI's vector store and its indexing status | `vector_store/openai.rb`, `app/jobs/vector_store/index_status_job.rb` |
| OCR prompts, one folder per model family | `app/prompts/ocr_<name>/` (`Ai::Config::Model::OCR_PROMPTS`) |

**Rules**

- **Decide what to send from capabilities, before sending.** In `generate`, a transport refuses an
  image to a model without `vision` and a PDF to one without `documents`, and a generation skips
  such a route (`Ai::Generation#needs`). RubyLLM sends a PDF as a file part to every compatible
  server, and most refuse it; llama.cpp answers an image it can't read with a 500. `ocr` is gated by
  the `ocr` capability alone and takes page images: OCR-only models have no `vision`.
- **Files go inline for extraction.** `auto_upload_large_files` stays off, so reading a statement
  never leaves it in a provider's Files API; the preset's inline limit
  (`pdf_limits` in `config/ai/presets/`) sends a bigger PDF another way. Indexing is separate: with
  OpenAI's vector store, a statement's search copy is uploaded to the Files API (purpose
  `assistants`), and Sure tries to delete it when the document is removed.
- **Files never enter a `.ai` event.** Events record each file's name and size.
- **A new way of reading** is a key in `Ai::PdfReading::WAYS`, a reason in `reason_for`, units in
  `units_for`, a "Read as" label in `config/locales/views/imports/en.yml`, and a row in
  `test/models/ai/pdf_reading_test.rb`.
- **Classification batches are capped; extraction batches aren't.** `Ai::PdfReading#read` reads up
  to `CLASSIFY_BATCHES` (3) text batches to decide whether a document is a statement, and a
  document it never recognizes as one isn't extracted. `ExtractBankStatement` then batches all the
  pages of a statement with no page cap, so extraction can span a long statement without every
  page necessarily being read.
- **Never drop an extraction.** One that fails its checks is kept and flagged for review. A
  statement without printed balances can't be reconciled: it's flagged as unchecked, and Auto
  stops at the first way that passes the other checks, since no other way could do better.
- **Embeddings come from the route's first embedding model, with no failover**: another model's
  vectors don't compare with the stored ones.
- **The search threshold is the embedding model's** (`ai_models.search_threshold`, default 0.3,
  read through `VectorStore.search_threshold`), for both stores: scores depend on the model.
- **pgvector keeps a chunks table per vector size** (`vector_store_chunks_<dims>`), created when
  first needed, so a model of another size starts its own table. Sure sends no `dimensions`.
- **A family's store belongs to one embedding identity** (`Ai::Embeddings.identity`: backend,
  embed endpoint and model, and on a vector store endpoint the family's own key when it holds one
  there, since that store lives in the key's account; an embedding model's vectors compare
  whatever key made them). Each copy records
  it in `family_documents.metadata` (`indexed_with`, `store_id`, `endpoint_url`, `family_key`).
  Search reads only the current identity's store; older copies are listed on the Documents page
  until a family admin re-indexes or deletes them (`OlderDocumentsJob`). Reach a copy through
  `Family#document_adapter`, never the configured adapter.
- **Documents' manifest depends on the store**: `document_chunks` to an embedding model,
  `whole_documents` to a vector store (`Ai::Routes.sends_for(:embed, family:)`), so a move between
  them asks the family again.
- **A feature that reads an upload shares PDF import's reading.** Its matrix row says
  `route_of: :extract_pdf`, so it reads with the same models, OCR entries included, under its own
  lane and consent row. Its generation includes `Ai::PdfReading::Pages`, declares its own feature
  and prompt, and sets a page cap. Its requester takes its record from the run's window and
  returns `Ai::PdfReading.new(file:, family:, user:, feature:, max_pages:).as_generation(Gen,
  start: Record.last_passing_way(account:, model:))`; `apply_ai` calls
  `remember_reading!(generation.outcome, tuned_model: generation.tuned_model)` on a record that
  includes `Ai::PdfReading::Remembered`. `accept:` says whether an answer is good enough to stop,
  or Auto should try the next way; an answer missing a page is never accepted, and an outage
  part-way raises `Ai::Error::Upstream`, so the job reads the file again. A route entry's `prompt` applies to every generation on those
  routes, so `extract_pdf`'s entries name none. The plan is
  `docs/proposals/v0.8/shared-document-reading.md` on #4440's branch.
- **Read a file only through `DocumentFile`**: its PDF pages render in `pdftoppm`, hardened in a
  child process, and a photo is cleaned (upright, resized, metadata and location stripped) by
  libvips behind a loader allowlist and a pixel cap. Don't call `pdftoppm` or libvips yourself,
  and keep file handling out of `Ai::`.

**Tests**

- `stub_ai` answers `embed` (one stable vector per text unless the block returns vectors) and
  `ocr` (a transcription per request) as well as `generate` and `judge`; a block can tell
  `EmbedRequest`, `OcrRequest` and `Request` apart, and `request.attachments` holds the files.
- `test/models/ai/pdf_reading/feature_reading_test.rb` reads as another feature would, with a
  stubbed matrix row and requester (`stub_const`): a photo, OCR, the page cap and the job.
- `test/fixtures/files/photos/` holds #5703's phone photos (EXIF rotation and a GPS location).
- `test/fixtures/files/statements/` holds the spike's two public sample statements: `bac_ocr.pdf`
  (an OCR'd text layer with errors, 13 transactions) and `impact_scanned.pdf` (a two-page scan).
- Live tests in `test/models/ai/live/`: `embed_live_test` (venus llama.cpp) and `ocr_live_test`
  (Cohere `parse-v5.0` and a local OCR model recorded; Mistral skipped without a key), skipped
  without a cassette or key.

## Upgrading RubyLLM

The Gemfile names one exact version. Chat leans on the persisted chat's exact behaviour (claims,
interrupted tool calls, queued messages, cancel), so every release, patches and Dependabot's PRs
included, is a change to review like Sure's own. @josh-sanders reviews them. Before merging a bump:

- **Run `test/models/ai/ruby_llm_internals_test.rb` first:** it fails when a private seam Sure
  uses (`Ai::RubyLlmInternals`) moved.

- **Read the changelog** for the persisted chat, tools, streaming, errors, usage and its ledger,
  and the defaults Sure overrides: `max_retries` 0, `request_timeout`, the system role (RubyLLM
  sends `developer`), `protocol:` always passed (`:openai` defaults to the Responses API), the
  Responses API's `store: false`, OpenRouter's app headers, `split_think_tags`,
  `auto_upload_large_files` off, and `RubyLLM::Accounting::Usage.ledger = nil`. The railtie's
  side effects are listed in `config/initializers/ruby_llm.rb`.
- **What Sure does because RubyLLM can't.** For each row of the chat table in
  [Transports and instrumentation](#transports-and-instrumentation), check whether the release makes
  it unnecessary, and delete Sure's version if so.
- **Usage counts.** RubyLLM's `input_tokens` excludes cached tokens, and fixes to a provider's
  counting change `llm_usages` from one release to the next.
- **Tables.** Run `bin/rails g ruby_llm:upgrade` and compare its migration with
  `CreateRubyLlmRecords`, the `ruby_llm_usages` operation and status lists included.
- **The model registry.** RubyLLM reads its model list (prices, capabilities) from
  `ruby_llm_models`. An AI worker booting on a new `RubyLLM::VERSION` upserts the gem's list
  into it (`Ai::ModelRegistry.refresh!`) and never unlists or deletes a row, so a local model a
  chat uses survives.
- **Prices.** `Ai::Config::Model#rate` and `#cost_for` are the only way to read one: the model's own
  prices over the registry's for `Ai::Config::Endpoint#registry_provider`, whoever bills the
  endpoint, which isn't always the provider it connects through (`#ruby_llm_provider`: Mistral
  connects as `:openai`). `UsageSubscriber` prices each request from the model in its call context.
  Don't use RubyLLM's `config.price`: it's one global table, so two endpoints, or two families, with
  a model of the same name would share a price. `Ai::RubyLlmInternals.priced_model` builds the priced
  model from private API; check it on an upgrade.
- **Tests:** `bin/rails test:prepare && bin/rails test test/models/ai test/architecture test/system/chats_test.rb`, then
  the PR's `ai-live` run, which calls the providers live (`AI_LIVE=1`). Recording the cassettes
  again is a separate run, with `RECORD_CASSETTES=1`, `AI_LIVE` unset and the providers' keys.
- **One live chat** on a dev server, with a tool round, a Stop, and a second message sent
  mid-turn. Write in the PR what ran and on which provider.
