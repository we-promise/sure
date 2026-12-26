# PR 7b: Instance AI pages (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §4.1–4.6, §6, §15 and §19
item 7b, [`pr-7a-config-tables.md`](pr-7a-config-tables.md) and
[`rubyllm-spike-report.md`](rubyllm-spike-report.md) (decisions register).
**Status** (2026-12-13): built, draft PR #6421 on stack #6292. Branch `feat/ai-instance-pages`, worktree
`~/src/sure-ai-7b`, test database `sure_test_ai_7b`. It is stacked on #6356
(`fix/eval-6330-follow-up`, the 7a eval follow-up), which is the top of stack #6292. 7c
([`pr-7c-family-keys.md`](pr-7c-family-keys.md)) goes on top of it. Code references are to
RubyLLM 2.2.3.

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "7b". It replaces this plan's
endpoint and route index pages, the categorization page, the "Advanced" sections and the local and cloud labels. Where the two differ, that document applies.

## Outcome

A self-hoster sets up AI on its own pages, with presets, instead of ENV and the hostings form.

After 7a, the hostings page still edits the old `Setting` fields, and `Ai::ConfigReloadJob` loads
them into the tables. 7b's pages write the tables directly. Under `AI_CONFIG` or the deprecated ENV
the pages are read-only, and the hostings AI sections are gone.

## Done when (§19 7b)

- [ ] A super admin sets up a cloud endpoint from a preset (key pasted, models and default routes
      filled in) and a local Ollama endpoint (`http://host.docker.internal:11434/v1`,
      `location: local`). Each feature is routed to an ordered list of models.
- [ ] A model without a capability the feature needs can't be picked: the form doesn't offer it,
      and `AiRoute` refuses it.
- [ ] A feature with no usable model says so on the routes page ("No model", or "No model can
      read PDFs").
- [ ] A key is never shown back (`"********"`), and a blank or masked submit keeps the stored key.
- [ ] Under `AI_CONFIG` the pages are read-only and say "Set by the AI config file". Under the
      deprecated ENV they say "Set by the old AI environment variables (deprecated)" and name
      `ai:export_config`. Writes are refused (403) in both cases.
- [ ] The pages read only `Ai::Config`, never the web's ENV or `Setting`. This closes the three
      #6294 review gaps: discovering external assistant models, the categorization notice and
      threshold, and the request timeout.
- [ ] The family AI controls leave the hostings page too (user call below).
      `/settings/ai/features` holds the assistant type and `/settings/ai/categorization` the
      threshold and shadow rate.
- [ ] Boot under the `ui` source no longer rebuilds the tables from `Setting`, and
      `Ai::ConfigReloadJob` is deleted.
- [ ] An endpoint can have an optional monthly spending limit, on spend on the operator's key.
      The endpoints page shows each endpoint's spend this month against it. At the limit, only
      the endpoint's paid models stop: a model counts as free only when its price is explicitly
      $0, and a model with no price stops. A feature left with nothing resolves
      `:cost_cap_reached`, and its notice names the limit and the reset day.
- [ ] Changing an endpoint's base URL stops earlier reasoning and signatures reaching the new
      gateway, and chats written before the change still load (closes #6389).
- [ ] The hosting guides have changed (list below). Screenshots of every page are in the PR.

## Design

```mermaid
flowchart LR
  subgraph web["web process"]
    P["/settings/ai/endpoints, models, routes, options"] -->|"Ai::ConfigEdit: source ui? lock, save, digest"| T
    F["/settings/ai/features, categorization"] -->|"family columns"| FAM[("families")]
  end
  T[("ai_endpoints / ai_models / ai_routes + 4 Setting values")] --> C["Ai::Config.current"]
  C -->|"read-only views, status per feature"| P
  W["AI worker boot"] -->|"AI_CONFIG: load file"| T
  W -->|"old AI ENV: LegacyEnvConfig"| T
  W -->|"neither: adopt rows as ui, load nothing"| T
```

```mermaid
sequenceDiagram
  participant A as super admin
  participant E as EndpointsController
  participant Edit as Ai::ConfigEdit
  participant DB as ai_* tables
  participant R as Redis stamp
  A->>E: POST /settings/ai/endpoints (preset openai, key)
  E->>Edit: create(AiEndpoint.from_preset)
  Edit->>Edit: refuse unless Ai::Config.current.source == :ui
  Edit->>DB: advisory lock, save endpoint, models, default routes for features with none
  Edit->>DB: Setting.ai_config_digest from the tables
  Edit->>R: Ai::Config.expire (new stamp)
  E-->>A: redirect to endpoint, notice
```

### Pages and routes

```ruby
namespace :settings do
  namespace :ai do
    # family admins
    resource  :features,       only: %i[show update]   # 7b: the assistant type only; 7d makes it the AI features page
    resource  :categorization, only: %i[show update]   # threshold and shadow rate (the shadow rate moves to Setting in 7e)

    # instance-wide: User#manages_instance_settings?; read-only unless the source is ui
    resources :endpoints do                              # new = pick a preset
      resources :models, except: %i[index show]
      get :agent_models, on: :member                     # an agent endpoint's /models, using its stored key
    end
    resources :routes, only: %i[index update], param: :feature do
      post :copy_chat, on: :member                       # replace this feature's list with chat's capable entries
    end
    resource  :documents, only: %i[show update]          # the embed route and the vector store backend
    resource  :options, only: :update                    # tool rounds, response timeout, local chat first
  end
end
```

| Page | Shows | Replaces |
|---|---|---|
| Endpoints (index) | Each endpoint, with its preset, location, URL host, model count, "key set", and this month's spend on its key against its limit ("$12.40 of $50.00") | `_llm_provider_selector`, `_openai_settings`, `_anthropic_settings`, `_jev_settings`, the external assistant's credential fields in `_assistant_settings` |
| New endpoint | A preset picker (`Ai::Preset.all`, plus "Custom"), then the endpoint form filled from it | The provider selector |
| Endpoint form | Name, URL, key (masked), location, timeout, JSON mode, monthly limit in US dollars (blank: none). Behind "Advanced" (`DS::Disclosure`): `responses_api`, `vector_store`, `streaming`, `exact_base_url`, `max_retries`, `parallel_requests`, `probe_check`, `extra_headers`, and for an agent `agent_settings` with "Load models". Keeps #4408's local-server help | `OPENAI_*`, `ANTHROPIC_*`, `JEV_*`, `EXTERNAL_ASSISTANT_*` fields |
| Model form | Name, capabilities (checkboxes), context window, output tokens, batch size, embedding dimensions, OCR prompt, the four prices. A model with no price, here or in RubyLLM's registry, shows: "No price: this model's spend isn't counted, and it stops when a limit is reached." | `LLM_CONTEXT_WINDOW`, `LLM_MAX_RESPONSE_TOKENS`, `LLM_MAX_ITEMS_PER_CALL` fields |
| Routes (index) | Each feature except `embed`, as Chat, Categories, Merchants, Bills, PDF import: the redesign's one vocabulary and order, shared with 7c's family routes page and 7d's consent rows. Every feature but chat has "Copy chat route". Each feature shows its needs, its ordered entries and their status. Entries can be added (capable models only), removed or moved up and down. Each entry's overrides (JSON mode, prompt, reasoning effort, context window) sit behind "Advanced". The page ends with Options: tool rounds, response timeout, local chat first |
| Documents | The embedding model (the `embed` route's one entry, or none) and the store: pgvector (with the column's dimensions and how many chunks it holds), Qdrant (its `QDRANT_URL` shown read-only, the key only as "set"), or the endpoint's vector store when the model's endpoint has one | The vector store option | `llm_provider`, `categorization_provider`, `_ai_local_chat_first_settings`, `ai_response_timeout` |
| AI features (family) | The assistant type. "External" is offered only when the `chat` route lists an agent endpoint (§6's control table) | The assistant type select in `_assistant_settings` |
| Categorization (family; preview-gated as today) | The confidence threshold, shown only when a `calibrated_confidence` model is in the `categorize` route (§6); the shadow rate; the shadow results | `_categorization_provider_selector`'s family forms and `_categorization_shadow_results` |

`chat_retention_days`, brand fetch and the non-AI sections stay on the hostings page. They aren't
AI configuration, so `AI_CONFIG` mustn't lock them.

### Code

| Piece | File |
|---|---|
| Base controller: `require_admin!`, the `instance_wide` macro (managers only; writes need source `ui`) | `app/controllers/settings/ai/base_controller.rb` |
| Instance controllers | `app/controllers/settings/ai/{endpoints,models,routes,options}_controller.rb` |
| Family controllers | `app/controllers/settings/ai/{features,categorizations}_controller.rb` |
| The one write path: source check, loader lock, save, digest refresh, stamp | `app/models/ai/config_edit.rb` |
| Endpoint from a preset (fields, models, default routes for features with none) | `AiEndpoint.from_preset`, using `Ai::Preset` |
| A route entry's model must meet the feature's needs (`Ai::Routes.needs_for`, `requires:`) | `AiRoute#model_meets_feature_needs` |
| Feature status for the page: no entries, or no capable entry | `Ai::Config#route_status(feature)` |
| Chat identity includes the base URL (#6389): `chat_provider` = `sure_<name>_<8-character digest of the normalised base URL>` | `Ai::Config::Endpoint#chat_provider`, `docs/llm-guides/ai-pipeline.md` |
| Endpoint limit: `monthly_cost_cap` on `AiEndpoint`, `Ai::Config::Endpoint` and `AI_CONFIG` | migration, `Ai::Config::Structure`, `Ai::ConfigFile` |
| This month's spend per endpoint, and whether a limit is reached | `app/models/ai/spend.rb` (7c adds the family totals) |
| Router `priced` line: drop paid entries on an endpoint over its limit; `:cost_cap_reached` with `detail` | `app/models/ai/router.rb`, `Ai::Availability`, `Ai::Route#paid?` |
| Boot: neither file nor old ENV → adopt the rows as `ui` | `Ai::ConfigFile.boot!`, `Ai::ConfigLoader.adopt!` |
| Settings nav: an "AI" group | `app/views/settings/_settings_nav.html.erb` |
| Views | `app/views/settings/ai/**` |
| Locale | `config/locales/views/settings/ai/en.yml` (plus `de`, as the AI keys have it) |

### Deleted

- **Views:** the hostings AI partials `_openai_settings`, `_anthropic_settings`, `_jev_settings`,
  `_llm_provider_selector`, `_categorization_provider_selector` and `_assistant_settings`. Also
  `_ai_local_chat_first_settings`, while `_categorization_shadow_results` moves. The
  `provider-settings` Stimulus controller goes if nothing else uses it.
- **`Settings::HostingsController`:** its AI code goes: `LLM_NUMERIC_MINIMUMS`, the
  `openai_*`/`anthropic_*`/`jev_*`/`llm_*`/`external_assistant_*` params,
  `update_categorization_*`, `update_assistant_type`, `load_external_assistant_models`,
  `reload_ai_config`, and `disconnect_external_assistant` with its route. Deleting the agent
  endpoint replaces that route.
- **Config reload:** `Ai::ConfigReloadJob`, and `Ai::ConfigFile.load_settings!`'s `ui` branch.
- **Old provider classes:** `Provider::Openai` and `Provider::Anthropic`, which are their
  config-reading remainder (§19 PR 6 left them for PR 7). The resolvers the deprecated path still
  needs move into `Ai::LegacyEnvConfig`: `custom_endpoint?`, `extra_headers`, `request_timeout`,
  `effective_model` and the model prefix lists. `Setting.validate_openai_config!` goes, and its
  rule becomes an `AiEndpoint` validation.
- **`AI_HEALTH_PROBE_TIMEOUT` field:** the `ai_health_probe_timeout` field leaves the form. Probes
  already use the endpoint's timeout (§4.5).

The old `Setting` AI fields stay: the deprecated ENV path still reads them, and the release that
deletes `Ai::LegacyEnvConfig` deletes them. Nothing writes them any more.

## User calls

- **Spending limits** (@josh-sanders, 2026-12-12, while reworking 7c for per-family routes).
  - An operator may set an optional monthly limit per endpoint, on everyone's spend on the
    operator's key. 7c adds the operator's limit per family and the family's own limit.
  - At a limit only paid models stop. A model is free only when priced at $0 explicitly. A model
    with no price stops.
  - The super admin sees the spend per endpoint. Spend isn't predicted: RubyLLM can't know a
    reply's tokens before it arrives, so the router compares the month's recorded spend with the
    limit.
  - The endpoint limit is in 7b because it is an instance setting, and it is useful without
    family keys.
- **The family AI controls move in 7b** (@josh-sanders, 2026-12-12; asked whether they should
  stay on hostings until 7d/7e/8b). Assistant type goes to `/settings/ai/features`, which 7d
  grows into the AI features page rather than adding a page that is thrown away later. The
  threshold and shadow rate go to `/settings/ai/categorization`. The hostings page loses its AI
  section entirely. 8b no longer moves the categorization page: it moves only prompts and usage.
- **Already in the redesign, carried over:**
  - It is all or nothing (§4.1).
  - The deprecated ENV makes the pages read-only (§4.5 step 3). An install with keys in ENV and
    tuning saved on the hostings page can no longer edit that tuning in the UI. It exports and
    picks one source, as the banner says.
  - Endpoints and routes ship in one part (§19).

## Technical calls

- **Every page write goes through `Ai::ConfigEdit`.**
  - It refuses unless `Ai::Config.current.source == :ui`, a check in the model layer as well as
    the controller's 403.
  - It runs under `Ai::ConfigLoader.with_lock`, so a worker booting with `AI_CONFIG` can't
    interleave with it.
  - It then writes `Setting.ai_config_digest` from the tables (`Structure.from_config(from_tables)`),
    so `ai:export_config` and 8a's digest check see what the pages saved.
- **The web writes the tables. That is not loading configuration.** §4.1's rule is that the web
  never reads `AI_CONFIG` or the old ENV. A form saving rows is the `ui` source, as §15's
  `@endpoint.save` shows.
- **Boot under `ui` loads nothing.**
  - Without the file and the old ENV, an AI worker leaves the rows alone. If the stored source
    was `config_file` or `legacy_env`, `ConfigLoader.adopt!` switches it to `ui` and keeps the
    rows. So "remove the variables and manage AI in the UI" (§4.5) keeps what they configured.
  - Tuning variables the worker still has (`OPENAI_MODEL`, say) are named as ignored in the boot
    warning (§4.5). The tables already hold what 7a loaded with them, so nothing changes at the
    upgrade itself.
- **Routes save one feature's whole list.**
  - `RoutesController#update` replaces the feature's entries in one transaction from the
    submitted order. That gives positions with no gaps and no drag-and-drop JavaScript: up and
    down are buttons that resubmit the list.
- **Agent model discovery stays a web request to the agent's `/models`**, as today. It uses the
  stored endpoint's URL and key through `Ai::Transport::Http`, never the web's ENV (gap 1). It
  lists models; it never calls one. Other endpoints have no discovery (register: "no model
  discovery", #3694).
- **"Copy chat route" copies models, not settings.**
  - It replaces the feature's list with chat's entries whose models have what the feature needs,
    in chat's order. Agent entries are dropped, and so are chat's per-entry overrides (prompt,
    JSON mode, reasoning effort), which belong to chat.
  - The page says what was skipped. It is one transaction through `Ai::ConfigEdit`, like any
    route save.
- **Documents has its own page** (@josh-sanders, 2026-12-12). The embed route and the store
  choose where document data goes and what re-indexing costs, so they don't sit among the
  per-feature routes.
  - 7b moves the route and `vector_store_backend` there.
  - 7e adds each model's score threshold, the dimension check and the confirm before moving or
    deleting indexed copies.
  - **Qdrant's URL and key stay in ENV** (@josh-sanders, 2026-12-12). Like `LANGFUSE_*`, they are
    a service's connection, not AI model configuration. The page shows the URL read-only, and the
    key only as "set".
  - **The `embed` route holds one entry** (@josh-sanders, 2026-12-12). Vectors from different
    models live in different spaces, often with different dimensions, so failing over to another
    embedding model would index or search in the wrong space.
    - `AiRoute` and the config structure refuse a second `embed` entry. An `AI_CONFIG` with two
      fails to load, and the error names the rule.
    - With no entry, document search is off (`:not_configured`).
- **An endpoint's chat identity includes its base URL** (closes #6389). Editing the URL is
  routine once 7b makes endpoints editable.
  - **Why.** Each endpoint chats as its own RubyLLM provider, so RubyLLM records which provider
    wrote each message, and strips one provider's reasoning (`reasoning`, `reasoning_content`,
    `reasoning_signature`) and thought signatures before another sees them. Today the slug is
    `sure_<name>`, so a new URL under the same name receives the old gateway's reasoning.
  - **The change.** `chat_provider` becomes `sure_<name>_<digest>`, where the digest is the first
    8 hex characters of the SHA-256 of the normalised base URL: scheme, host, port and path, with
    no trailing slash. An agent endpoint is covered too, because its `external_assistant_url` is
    its base URL.
  - **What follows from it.** `Ai::Config#apply_prices` keys prices by `chat_provider`, and
    `Structure`'s twin check compares it, so both follow with no change. `CHAT_PROVIDERS` caches a
    class per slug, so a new URL gets a new class.
  - **Old chats.** A message's model row in `ruby_llm_models` keeps the old slug and still loads.
    The first turn after the change sees a different provider, so RubyLLM drops the earlier
    reasoning once, as when a chat moves to another model. The upgrade to 7b changes every slug,
    so each existing chat loses its earlier reasoning once. Answers and tool results are kept.
  - **The key isn't part of the identity.** A rotated key, or a family key in 7c, on the same
    URL serves the same gateway. Old `ruby_llm_models` rows under earlier slugs are left in
    place. They are small, and a message may point at them.
- **Design decisions** (2026-12-12, from the sketch review):
  - Endpoints and Routes stay two pages, each linking to the other. One answers "where can AI
    run", the other "what does each feature use".
  - Up and down buttons reorder lists. They work with a keyboard and a screen reader, need no
    JavaScript, and a list rarely holds more than four entries.
  - The advanced endpoint fields are folded by default (`DS::Disclosure`), because a preset
    fills them.
- **Presets fill default routes only for features with no route**, so adding a second endpoint
  never reorders what the admin built.
- **How the endpoint limit is enforced.**
  - The spend is a sum of `llm_usages.estimated_cost` this calendar month (UTC) where `provider`
    is the endpoint's name. 7c narrows this to `family_key = false`.
  - The limit is checked before each call, so it can overshoot by one call or batch.
  - `monthly_cost_cap` is in the config structure, so it is in `AI_CONFIG`, the export and the
    digest. The deprecated ENV has no limit.
- **Paid or free comes from the price.** The model row's prices are used, else RubyLLM's registry
  prices. A model is free only when both input and output are $0. No price at all means paid.
- **Calls made during the build** (2026-12-12):
  - **Merchants is one row for two features.** The row saves its list to `detect_merchants` and
    `enhance_merchants` alike (`Ai::Routes.saved_with`); a per-entry prompt stays on the first.
  - **Capability and URL checks are page rules.** `AiRoute#model_meets_feature_needs` and
    `AiEndpoint`'s URL-or-preset check run in the `:page` validation context only, so a config
    file or the old ENV that lists an incapable model still boots (the router skips it).
  - **A PDF import entry may serve either part.** An OCR-only model is a valid entry; a list
    with no model that can write shows "No model can read PDFs" (`route_status`), rather than
    refusing the save.
  - **"Free" for an embedding model.** An embedding model has no output price, so a model is free
    when input is $0 and output is $0, or when it is an embedding model with input $0.
  - **A tuning variable alone doesn't make the ENV the source.** Boot picks the deprecated ENV
    only when a variable that names a provider is set; `AI_LOCAL_CHAT_FIRST` alone is ignored and
    named in the warning.
  - **`Setting.validate_openai_config!` is gone, not moved.** A route always names a model, and
    `AiEndpoint`'s page validation needs a URL or a preset, so its rule has nothing left to check.
  - **The old provider resolvers moved to `Ai::LegacyEnvConfig::Openai` and `::Anthropic`**, used
    by the deprecated ENV path, the health checks and the eval's provider factory.
    `Provider::Registry` lost its `:llm` concept, and the unused `Assistant.builtin_provider` went
    with it.
  - **A refused write is plain text with 403.** The pages show no forms when read-only, so only a
    stale page or a crafted request gets one.
  - **The AI check timeout stays on the Self-Hosting page** (General). It bounds the System health
    checks only, isn't part of the AI configuration, and can be changed whatever the source is.
  - **The Jev helpers of the hostings page are deleted**; their two ENV tests moved to
    `Ai::LegacyEnvConfig::Jev`, and the shadow summary to `Settings::Ai::CategorizationsHelper`.
  - **Local chat first also makes Stop instant** (2026-12-14, after crmne/ruby_llm#1965 was
    declined). Off, a chat cancel waits for RubyLLM's next checkpoint. On, `Ai::Conversation`
    shuts a cancelled run's socket through `Ai::Transport::Cutoff` (moved from 6e, and the gate's
    socket code now lives there too). It's one switch for one kind of install, with no new setting.

## Hosting guides (from §19 7b)

- **`docs/hosting/ai.md`:**
  - Covers a server on the Docker host (#4649) as an `ollama` endpoint at
    `http://host.docker.internal:11434/v1`, `location: local`, serving `embed` as well as chat,
    with `host.docker.internal` in `NO_PROXY` behind the proxy.
  - Says to keep `.env.ai_config_secrets` when it is used as an `env_file:`, and to delete it
    only once the values are in a secret store.
  - Its routing paragraph loses the global ENV override and `ASSISTANT_TYPE`.
- **`docs/hosting/docker.md`:** how to add an agent endpoint and a `chat` route before choosing
  External.
- **`docs/llm-guides/ai-pipeline.md`:**
  - "Adding a configuration field" adds the field to the endpoint or model form.
  - The chat paragraph says the slug carries the base URL's digest, and drops "keeps the earlier
    reasoning (#6389)".

## Tests

- **Controllers:**
  - Non-managers are redirected and family admins reach only the family pages.
  - Each write gets 403 under `config_file` and under `legacy_env`.
  - Keys are masked, and a masked submit keeps the key.
  - The preset create fills models and default routes.
  - A route update reorders the entries.
  - The endpoints page shows spend against the limit.
- **Models:**
  - `AiRoute` refuses an incapable model, including `extract_pdf`'s `requires: :generation`.
  - `Ai::ConfigEdit` refuses under a non-`ui` source and refreshes the digest.
  - `from_preset` leaves existing routes alone.
- **Chat identity (#6389):**
  - A chat answered on one URL, then the endpoint's URL is edited: the next request carries none
    of the first gateway's reasoning or signatures.
  - A rename or key change that keeps the URL keeps the slug's digest.
  - A chat written under the old `sure_<name>` slug loads and continues.
  - Prices still resolve under the new slug.
- **Spend and the router:**
  - An endpoint over its limit drops its paid entries and keeps its $0 ones.
  - A model with no price stops.
  - When nothing is left: `:cost_cap_reached`, with the endpoint and the reset day.
  - The month is UTC.
- **Boot:** `adopt!` keeps the rows and switches the source; `ui` boot writes nothing.
- **Guard:** a test that no view under `settings/ai` reads `ENV` or `Setting.openai_*` etc.
  (gaps 1–3).
- **System test:** the Done-when walk-through (OpenAI preset plus local Ollama, two entries routed
  and reordered, the read-only banner under the file source).

## Size (guide: ~1,000–3,000 new production lines)

| Part | Estimate |
|---|---|
| Controllers and `Ai::ConfigEdit`, `from_preset`, `route_status`, `adopt!` | ~550 |
| Endpoint limit: column, config field, `Ai::Spend`, router line, `Availability` detail | ~150 |
| Chat identity with the base URL's digest (#6389) | ~10 |
| Views (endpoints, models, routes, options, features, categorization) and nav | ~1,050 |
| Locale (en; de copied) | ~250 |
| **New production lines** | **~2,000** |
| Deleted (hostings AI partials ~640, controller ~300, `Provider::Openai`/`Anthropic` ~200, reload job) | ~−1,200 |

If it ends up above the budget, it is split only where a hostings section drops out whole
(§19): the family pages first.

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7b |
|---|---|
| Configuration in the database (§19 PR 7) | Pages write the tables; no ENV, no `Setting` reads in views |
| One ordered model list per feature | The routes page edits that list; the router is unchanged |
| New providers only as presets; no model discovery (#3694) | The preset picker; discovery only for agents, as today |
| A preset's JSON-schema dialect | Kept from 7a; the form shows the preset, which can't be changed |
| `reasoning_effort` only on `thinking` models (#3605) | The field shows only for those models; `AiRoute` validates it |
| RubyLLM `config.price` (2.2.3), and #1929 on `main` changing its shape | Price fields write `ai_models`, and 7a's `apply_prices` passes them on. On the upgrade past 2.2.3, `apply_prices` must use `text_tokens: { standard: { input_per_million: … } }` |
| Per-family cost caps (register; changed by the 2026-12-12 call) | The endpoint limit here; the family limits in 7c |
| RubyLLM `Chat#count_tokens` (2.2.3) | Not used for limits: input only, not on every provider, and an extra request |
| crmne/ruby_llm#1720 `request_headers` (on `main`, unreleased) | No change in 7b; #6278 removes the embed subclass when it ships |

## Known limits and follow-ups

- **No "test this endpoint" button.** Probes and their results on these pages are 8a's (health),
  and 7c adds the queued probe for a family key.
- **Old routes:** the hostings AI fields have no redirects. The page stays, and its AI section
  points to `/settings/ai/endpoints`.
- **Endpoint limit:** an endpoint's spend restarts when the endpoint is renamed, because
  `llm_usages.provider` holds the name. Spend on unpriced models isn't counted.
- **#3694 (model suggestions from `/models`) conflicts with 7b.**
  - It adds suggestions to the hostings OpenAI model field, which 7b deletes. The register also
    keeps model discovery out of scope.
  - Follow-up #6418 (a sub-issue of #6277), which reverses that register row if accepted: reuse
    #3694's `ModelCatalog` as "Load models" on the model form for any compatible endpoint, as
    agents already have. That includes OpenRouter's `/models/user`.
  - It lists models and never calls one, so the web still never calls a model.
- **Prompts and usage** stay at `/settings/ai_prompts` and `/settings/llm_usage` until 8b.
