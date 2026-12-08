# PR 7a: AI config tables and the config file (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §4.1–4.7 and §19 item 7a,
[`rubyllm-spike-report.md`](rubyllm-spike-report.md) (decisions register) and
[`pr-6-chat.md`](pr-6-chat.md).
**Status** (2026-12-08): built locally on `feat/ai-config-tables`, on top of #6268 6f
(`feat/ai-chat-prompt`) in stack #5504, which is based on `refactor/ai-plumbing-2`. It has not
been pushed and has no PR. Code references are to RubyLLM 2.2.3.

## Outcome

The web and the workers read the same AI configuration rows, and an operator can configure
everything in one file.

Before 7a, every process rebuilt `Ai::Config.current` from its own ENV and `Setting`
(`Ai::LegacyEnvConfig`), so a web container and a worker with different variables disagreed about
which model a feature used. That was drift bug 4. Now the configuration lives in three tables.
Only an AI worker writes them, and every process reads them.

## Done when (§19 7a)

- [x] The `ai_endpoints`, `ai_models` and `ai_routes` tables, whose models validate as §4.2
      requires.
- [x] `Ai::Config.current` is read from the tables and is the same in every process. It is
      rebuilt when the version stamp changes.
- [x] `AI_CONFIG` loads at AI worker boot, using presets and `${VAR}` secrets. A file that
      doesn't load stops the worker and names the line.
- [x] The deprecated AI ENV loads at AI worker boot as the `legacy_env` source, and the UI warns
      about it.
- [x] Settings saved on the hostings page reach the tables through `Ai::ConfigReloadJob`. Under
      the config file, the hostings page refuses them.
- [x] An ENV-free data migration moves settings saved in the UI into the tables.
- [x] `ai:export_config` output loads back with the same digest (tested).
- [x] Cohere's schema dialect comes from its preset.
- [x] The `embed` endpoint's `extra_headers` are sent on embedding requests and by the embedding
      probe.
- [x] The RubyLLM registry is refreshed on a gem upgrade without touching local models. Calls
      are priced from RubyLLM, with `ai_models` prices taking precedence.
- [x] Test helpers read the new fixtures. The architecture config test is rewritten.

## Design

```mermaid
flowchart LR
  F["AI_CONFIG file"] -->|"Ai::ConfigFile, worker boot"| L("Ai::ConfigLoader.load!")
  E["deprecated ENV + Setting"] -->|"Ai::LegacyEnvConfig, live inputs: worker boot or ConfigReloadJob"| L
  M["saved settings rows"] -->|"data migration, stored inputs"| L
  H["hostings save"] -->|"enqueues Ai::ConfigReloadJob on ai_interactive"| E
  L -->|"advisory lock, upsert, source, digest"| T[("ai_endpoints / ai_models / ai_routes + Setting")]
  L --> S["Ai::SharedState ai/config/version"]
  T --> C["Ai::Config.current, per process"]
  S -->|"read once per request or job"| C
  C --> R["Ai::Router, transports, VectorStore, Sequencer"]
  C -->|"ai_models prices"| P["RubyLLM.config.price"]
```

```mermaid
sequenceDiagram
  participant W as AI worker (boot)
  participant DB as ai_* tables
  participant R as Redis (SharedState)
  participant Web as web process
  W->>W: AI_CONFIG? parse file : old ENV? LegacyEnvConfig : source ui
  W->>DB: load! (skip when digest and source match)
  W->>R: new stamp
  Web->>R: stamp (once per request)
  Web->>DB: rebuild snapshot if stamp changed
```

### Sources

There is one source at a time, `Setting.ai_config_source`:

| Source | Written by | Hostings AI settings |
|---|---|---|
| `config_file` | `Ai::ConfigFile.boot!` from `AI_CONFIG` | refused, with a notice |
| `legacy_env` | `boot!` from the deprecated ENV, and `ConfigReloadJob` | saved, then reloaded; a deprecation banner names `ai:export_config` |
| `ui` (default) | the data migration and `ConfigReloadJob` | saved, then reloaded |

### Code

| Piece | File |
|---|---|
| Tables and validations | `db/migrate/20261208000001_create_ai_config_tables.rb`, `app/models/ai_endpoint.rb`, `ai_model.rb`, `ai_route.rb` |
| Structure, canonical form, digest | `app/models/ai/config/structure.rb` |
| Loader (advisory lock, upsert by name, digest skip) | `app/models/ai/config_loader.rb` |
| Snapshot and stamp | `app/models/ai/config.rb` (`current`, `expire`, `from_tables`, `apply_prices`) |
| Config file, presets | `app/models/ai/config_file.rb`, `preset.rb`, `config/ai/presets/*.yml`, `config/ai.example.yml` |
| Pure legacy builder | `app/models/ai/legacy_env_config.rb`, `legacy_env_config/inputs.rb` (`Inputs.live`, `Inputs.stored`) |
| Boot hook | `config/initializers/sidekiq.rb` (only on processes running the `ai` or `ai_chat` capsules) |
| Reload after hostings saves | `app/jobs/ai/config_reload_job.rb`, `Settings::HostingsController#reload_ai_config` |
| Data migration | `db/migrate/20261208000002_load_ai_config_from_settings.rb` |
| Export | `app/models/ai/config_export.rb`, `lib/tasks/ai.rake` (`ai:export_config`) |
| Schema dialect | `app/models/ai/schema/dialect.rb` |
| Registry refresh | `app/models/ai/model_registry.rb` |

## User calls (@josh-sanders, 2026-12-08)

- **Settings saved in the UI move by an ENV-free data migration**, as §4.5 says. Asked first
  whether all the settings were in the worker container: several `Setting` fields fall back to
  ENV when nothing is saved, and the container that runs migrations need not be the one AI jobs
  run in. So `Ai::LegacyEnvConfig` became a pure builder over its inputs. The migration reads
  only the saved rows (`Setting.stored`), never ENV.
- **Prices follow RubyLLM:** "it allows custom pricing to supplement the built-in pricing".
  `ai_models` has nullable `input`, `output`, `cache_read` and `cache_write` costs per million
  tokens. Each snapshot rebuild hands them to `RubyLLM.config.price(model, provider:, **prices)`.
  A rate left blank, and the long-context and batch tiers, stay as in the registry.
  `config/llm_pricing.yml`, `LlmUsage::PRICING`, `calculate_cost`, `find_pricing`,
  `infer_provider`, `bin/update_llm_pricing`, `lib/llm_pricing_updater.rb` and the
  `llm-pricing.yml` workflow are deleted. `UsageSubscriber` records `tokens.cost` (RubyLLM's,
  or the provider's reported cost).

- **Old AI variables already slated to go are dropped in 7a, with a simple fix each; the real
  work stays where it was planned** (2026-12-08): `ASSISTANT_TYPE`,
  `CATEGORIZATION_CONFIDENCE_THRESHOLD` and `CATEGORIZATION_SHADOW_RATE` stop overriding the
  family's values; `AI_HEALTH_PROBE_TIMEOUT` and `AI_HEALTH_PROBE_CACHE_TTL` stop overriding the
  setting and the 60-second default. `LLM_MAX_HISTORY_TOKENS` and `LLM_SYSTEM_PROMPT_RESERVE`,
  which nothing read, leave the example files. An AI worker names any of them it finds at boot
  (`Ai::LegacyEnvConfig::DROPPED_VARIABLES`); `docs/hosting/ai.md` has the upgrade table.
- **The web no longer reads the old AI ENV where it decides something** (2026-12-08): the AI
  health page's chat checks read the `chat` route from the tables, and the hostings page locks a
  field when the variable is set on the web *or* on the AI worker that loaded it
  (`Setting.ai_legacy_env_variables`, names only).

## Technical calls

- **The version stamp lives in `Ai::SharedState` (Redis), not `Rails.cache`**, which is per
  process on installs without `REDIS_URL`. The key is `ai/config/version` with a 30-day TTL. A
  missing stamp makes a new one, so the next read rebuilds. A process reads the stamp once per
  request or job (`Ai::Config::Current.stamp`), so one request never sees two configurations.
- **Worker boot and a hostings save load the same thing.** Both call
  `Ai::ConfigFile.load_settings!`: the saved settings with the worker's AI ENV over them. Found
  by the release scan: the data migration reads saved values only, so an install with keys in
  the UI and tuning in ENV (`OPENAI_MODEL`, say) got a different configuration from the
  migration than from its next save. 7b's pages write the tables directly, so there boot must
  stop rebuilding a `ui` configuration from `Setting`.
- **A saved value the tables refuse doesn't stop the upgrade.** Old releases never checked saved
  URLs; the data migration, worker boot and a save each leave the tables as they were and say
  why (`say`, the log, `DebugLogEntry`).
- **Upgrade path, checked against every stable release** (23, v0.6.0 to v2026.11.30): each
  upgrades straight to 7a. Every AI setting any release saved is read under the same name and
  format; plaintext tokens from before v0.7.0 still decrypt; no migration since v0.6.0 is
  squashed or needs code 7a removed.
- **The web never loads AI configuration.** Hostings saves reach the tables through
  `Ai::ConfigReloadJob` on `ai_interactive`, run by an AI worker. That worker has the ENV that
  AI jobs have always read, so an install half-configured by ENV and half in the UI keeps
  resolving as it did.
- **The digest is computed over a canonical structure.** Every field is written out, and
  endpoints, models and features are sorted by name. Workers restarting together write nothing:
  the loader takes `pg_advisory_xact_lock` and skips when the digest and source match.
- **Endpoints are upserted by name and models by endpoint and name**, so their ids survive a
  reload; routes are replaced. Families' choices that point at an endpoint (7b on) survive.
- **The legacy token guard is a route override.** Custom servers without `LLM_CONTEXT_WINDOW`
  kept a 2048-token window on every feature but PDF import. That window is now
  `ai_routes.context_window` on those routes, and the model keeps its real window. So the
  export says what the guard did, and a config file can drop it.
- **Export compacts against what the file would get back.** A field equal to its default, or to
  what the endpoint's preset supplies, is left out. `preset` itself is kept, and `models:` is
  always written, so the preset's model list never comes back. Keys become
  `${AI_KEY_<ENDPOINT>}` and static headers `${AI_HEADER_<ENDPOINT>_<NAME>}`. `{session_id}`
  headers are written as they are.
- **Embed headers go through a provider subclass.** RubyLLM 2.2.3's `embed` takes no
  per-request headers (crmne/ruby_llm#1556). Its public hook is `Provider#headers`, so an
  endpoint with static headers embeds through `sure_embed_<name>`, a subclass whose `headers`
  merges them in, registered on first use like chat's providers. `{session_id}` headers are
  left out. OCR still refuses static headers.
- **The registry refresh only upserts.** `Ai::ModelRegistry.refresh!` runs at AI worker boot
  when `RubyLLM::VERSION` differs from `Setting.ruby_llm_registry_version`. RubyLLM's
  `save_to_database` would unlist or delete every model the gem doesn't list, local models
  included.
- **Tests read the fixtures.** `fixtures :all` loads `ai_endpoints`, `ai_models` and
  `ai_routes`, which mirror the old hand-built `AiTestHelper.test_config`, so every test has AI
  configured. `use_ai_routes`, `use_ai_model_settings` and `use_no_ai` still override the
  configuration in memory. `in_ai_setup` loads each C1–C9/M1–M5 setup into the tables, as an AI
  worker would.

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7a |
|---|---|
| Configuration in the database after chat (§19, PR 7) | After PR 6; chat reads `response_timeout`, `max_tool_rounds` and session headers from the snapshot |
| One ordered model list per feature, failover down the list | `ai_routes` (feature, position), unchanged router |
| Strict JSON-schema dialects: each preset carries its dialect, 2c's `auto` stays | `schema_dialect: cohere` in `config/ai/presets/cohere.yml`, applied in `RubyLlmAdapter` |
| The deprecated ENV lists only the preferred LLM in each generation route | Kept: `LegacyEnvConfig` builds the same routes; `ai_config_test` compares every setup with `Assistant.builtin_provider` |
| No failover from Jev in the deprecated ENV's `categorize` route | Kept |
| Auto-upload of large files off; PDFs inline within the preset's limits | `pdf_limits` moved from `Endpoint::PDF_LIMITS` into the openai and anthropic presets |
| Usage from RubyLLM's `usage.ruby_llm` events, one row per request | Unchanged; cost is now `tokens.cost` only |
| No RubyLLM `with_fallbacks` inside an entry | None added |
| RubyLLM `Configuration#price` (2.2.3) | Used for `ai_models` prices |
| RubyLLM `Provider#headers` (2.2.3) | Used for embed headers until crmne/ruby_llm#1556 |

## Known limits and follow-ups

- **Onboarding (#5808 on `main`, #4776 open, tracked in #5837).** #5808's Tools/AI step writes
  only user preferences and `users.ai_enabled`, so it works on 7a unchanged. Its setup warning
  now points at the AI config file when that owns AI. #4776's per-family keys
  (`family_ai_configurations`, a family-aware `Provider::Registry`, a live "Save and test" in the
  request) conflict with 7a. Build #5837's per-family credentials on the `ai_*` tables instead,
  as endpoints a family owns and a worker loads, test keys with a queued probe, and decide how
  family endpoints combine with `AI_CONFIG`.

- RubyLLM can't unset a price. A cleared rate goes back to the registry's (`Ai::PriceOverrides`).
  For a model the registry doesn't list, its calls record N/A until the process restarts.
- Each AI worker's own digest (in its Sidekiq process info) and the "AI workers have different
  AI config" health warning are 8a's (§19 8a, §4.4). 7a records the digest in
  `Setting.ai_config_digest` only.
- OCR requests still refuse an endpoint's static headers. #6278 (under tracker #6277) removes the
  refusal and the embed subclass once a ruby_llm release ships `request_headers`
  (crmne/ruby_llm#1720).
- The hostings AI sections still edit the old `Setting` fields; 7b replaces them with pages over
  the tables.
