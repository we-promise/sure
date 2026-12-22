# PR 8a: AI health (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §19 item 8a, §13 (health
checks), §5.4 (down marks and the "AI unavailable" notice), §4.4 (config digests), §8.2 (shadow
agreement), §10 (usage metadata, tracing modes), §11 (gates and workers) and §17
(`ai_diagnostics_test`); [`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md),
[`pr-7d-features-consent.md`](pr-7d-features-consent.md) and
[`pr-7e-shadow-embedding-retention.md`](pr-7e-shadow-embedding-retention.md). Register rows:
"Health probes as jobs", "One worker per local host" and "#4237's health signals" in
[`rubyllm-spike-report.md`](rubyllm-spike-report.md).
**Status** (2026-12-17): built as draft #6532, `feat/ai-health` (worktree `~/src/sure-ai-8a`, test
database `sure_test_ai_8a`), on #6529 (7e's translations) at the top of the stack. English only; the
other locales follow in their own PR: translations draft #6566 (`i18n/ai-health-locales-fix`, based on `feat/ai-health`). 8b doesn't depend on it. Two things the plan didn't have:
- A gateway's automatic model, which another model answers, counts as up and isn't marked down
  (`Ai::Error::OtherModel`).
- `Ai::FeatureStatus` ignores the admin's own AI switch, which says nothing about the household.

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "8a". It replaces this plan's
health page, which becomes state on each row plus an AI tab on System health. Where the two differ, that document applies.

## Outcome

Whoever manages the instance sees which endpoint, model, lane or worker is in trouble, and why a
feature can't run, and can copy a report that is safe to paste into a bug. A family admin is told
when a feature the household uses stops working, and the feature's row says why.

## Done when (§19 8a)

- [x] Every feature that can't run says why, in words, on its row and the health page.
- [x] Two AI workers that loaded different configurations are named.
- [x] Checks use the same client, headers and timeout as real calls; PDF checks use `extract_pdf`'s
      models and endpoints.
- [x] Health and evals agree on "down": both read `Ai::DownMarks::FAILOVER`.
- [x] The diagnostics hold no keys, headers, family names, prompts, transactions or local host names.
- [x] The Tracing panel shows the mode and destination.
- [x] The banner appears only for a feature that stopped working.
- [x] Screenshots are in the PR.
- [x] **The model line** (added 2026-12-17). Both bill suggestion dialogs show the model and endpoint
      that answered, and the one it switched from. Reuses 6a's line.
- [x] **`NoAiSmokeTest`** (added 2026-12-17). Every main page works with no AI set up.

## Design

```mermaid
flowchart LR
  B[Run checks] --> J["Ai::ProbeJob, one per model"] --> S[(Ai::SharedState<br/>results, 24 h)]
  J -->|unreachable| D[(Ai::DownMarks)]
  C[Production calls] --> D
  C -->|failed_over_from, escalated_from, rejected| U[(llm_usages)]
  W[Worker startup] -->|labels: digest, threads, tracing| P[(Sidekiq::ProcessSet)]
  G[(Ai::Gate::State)] --> H
  S & D & U & P --> H["Ai::Health"]
  H --> PG["Health page"]
  H --> CD[Copy diagnostics]
  D --> F["Ai::FeatureStatus"] --> R[AI features rows]
  F --> N[Banner]
```

### What exists today (7e, #6518)

- **Checks:** `Ai::ProbeJob` runs every check in one job, with a 5 s timeout
  (`Setting.ai_health_probe_timeout`). Results last 60 s. `AiHealth::Probe` already goes through the
  transports. Jev's probe refuses ("no health probe yet").
- **Workers:** `WorkerAiHealth` records only the worker that ran the job. Nothing records which
  configuration each worker loaded at boot.
- **Down marks:** `Ai::DownMarks` is in `Rails.cache`, which web and worker don't share without
  `REDIS_URL`. It can say passing or failing, but not which mark or error.
- **Gates:** `Ai::Gate::State` publishes holders, waiters and interruptions, but not the gate's size.
- **Rates:** no usage row records a failover or escalation. An unusable answer leaves its row as
  `succeeded` with no error, because the request itself worked.

### Checks

- **One job per model** in any route, on `ai_background`. `Busy` already puts the job back.
- **What is checked:** reachability (the endpoint's `probe_check`), then each declared capability:
  `tools`, `structured_output`, `vision`, `documents`, `ocr`, `embedding`, `judge`.
  - `streaming`, `thinking` and `calibrated_confidence` show as declared only.
  - `vision` and `documents` reuse `SyntheticPdf` on that model's own endpoint. This fixes the
    #6294 finding, since nothing borrows chat's connection any more.
  - `judge` sends Jev one made-up transaction.
  - An external assistant gets only `:models`, never a chat turn.
- **Vector stores** keep their own checks: list one store (OpenAI), or extension and tables (pgvector).
- **The timeout is the endpoint's.** `Setting.ai_health_probe_timeout` and its Self-Hosting field go.
  `Ai::KeyProbeJob` (7c) uses the endpoint's timeout too.
- **Context window:** presets gain `context_probe:`, added to `Ai::Preset::KEYS` so it isn't read as
  an endpoint field.
  - `llama_cpp_props`: `default_generation_settings.n_ctx`. Share the `/props` request with
    `Ai::Sequencer.server_slots`.
  - `ollama_show`: `<architecture>.context_length` (confirmed on sure-dev, 0.40.12). That is the
    model's maximum. While building, check whether `/api/ps` gives a loaded model's real context,
    and prefer it if so.
  - A declared window above the server's gives a warning. Nothing is changed.

### Rates (last 7 days, the operator's keys)

- `Ai::Generation#on_routes` and `Ai::Conversation#answer` pass the route they left, and the error, to
  the next call through `Ai::CallContext`. `UsageSubscriber` writes it as `failed_over_from` or
  `escalated_from`.
- An unusable answer sends a `reject.ai_answer` event with its call id. The subscriber puts
  `error_class` on that call's newest row, which stays `succeeded` because it was billed.
- The page shows, per model and feature: calls, % unusable, % escalated, % failed over. `Preempted`
  and cancelled requests are left out. Calls from before the upgrade have no rates.

### Health page (`Settings::Ai::HealthController`, `show` and `create`)

For `manages_instance_settings?`. Use `instance_wide(read_only: %i[show create])`, so checks also run
when the config comes from a file. Opening the page never calls a model.

| Section | Shows |
|---|---|
| Features | each feature that can't run for the instance, and why, in words |
| Endpoints and models | up or down, latency, age, declared and confirmed capabilities, down mark and its error, context warning, rates |
| Document store | adapter, its checks, the pgvector extension and tables |
| Shadow agreement | per model pair and confidence band (<0.5, 0.5–0.7, 0.7–0.9, ≥0.9): count and % agreed. No transactions or family names |
| Lanes and workers | queue depths; each local host's gate (size, holders, waiters, interruptions); AI threads per worker |
| Configuration | source and digest. Warns "AI workers have different AI config" and names them |
| Tracing (read-only) | mode, destination host, whether prompts leave the server; warns when Langfuse keys and `OTLP_ENDPOINT` are both set |

- **Two workers on one local host:** warn when more than one worker has AI threads, a local endpoint
  exists and `ai_local_chat_first` is on.
- **Copy diagnostics** (`Ai::Diagnostics`, `clipboard_controller.js`) has §13's list. It is built from
  allowed fields only, never by scrubbing a full dump:
  - local endpoints become `local-1`, workers `worker-1`, and a private tracing host "self-hosted";
  - a model named by file path keeps only the file name;
  - errors are class and time, never the message.
- **The old tab goes.** `/admin/system_health?tab=ai` redirects to the new page.

### AI features rows and the banner

- `Ai::FeatureStatus` wraps `Ai.availability` and adds `:down` when every route in the plan is
  marked: "Categories is unavailable: gpu can't be reached." The router still never looks at
  liveness. `ai_feature_status` uses it.
- The banner is for family admins and links to the row. Dismissing it is a session value, so it
  returns at the next sign-in.
- It runs on every page, so all marks are read in one Redis `MGET`.

### Code

| Area | Files |
|---|---|
| Checks | `app/models/ai_health/probe.rb` (takes a model and check), `app/jobs/ai/{probe,key_probe}_job.rb`, `app/models/ai/transport/{base,jev}.rb`, `app/models/ai/preset.rb`, `config/ai/presets/{llama_cpp,ollama}.yml` |
| Health | new `app/models/ai/{health,diagnostics,feature_status}.rb`; `down_marks.rb`, `shared_state.rb` (read many), `gate/state.rb` |
| Rates | `call_context.rb`, `generation.rb`, `conversation.rb`, `instrumentation/usage_subscriber.rb` |
| Workers | `config/initializers/sidekiq.rb`, `config_file.rb`, `config_loader.rb` (return the loaded digest) |
| Pages | `settings/ai/health`, `features/_row`, `_settings_nav`, a banner partial in the layout, `routes.rb` |
| Deleted | `AiHealth` (except `Probe`), `WorkerAiHealth`, `_ai_status*`, `ai_status` and `run_ai_checks`, the probe timeout setting, their locale keys in all locales |
| Docs | `docs/hosting/ai.md`, `docs/llm-guides/ai-pipeline.md` |

Keep `WorkerAiHealthCheckJob` unless its one-release grace has passed
(`jobs_queued_before_the_upgrade_test`).

## User calls (@josh-sanders, 2026-12-16)

1. **The banner is for features that stopped working:** every model down, a spending limit reached,
   or consent outdated. `:not_configured` and `:capability_missing` show only on the feature's row
   and the health page. This narrows §5.4.
2. **Check results are kept 24 hours with their age**, and look stale after 5 minutes. The old 60
   seconds becomes the shortest gap between two checks of one model.
3. **One PR, whatever its final size.** It isn't split if it passes ~2,000 lines.

## Technical calls

- **Worker facts go in Sidekiq labels**, set at startup: config source and digest, AI threads,
  tracing mode. Sidekiq publishes labels for each process (§4.4's "process info"), so they go when
  the worker does.
  - The digest is of what that worker *loaded*. The tables hold only the last load, so comparing
    snapshots would never show two workers with different files.
- **Down marks move to `Ai::SharedState`**, so the web sees a worker's marks on every install. If
  Redis can't be read, nothing counts as down.
- **A failed reachability check marks production down** (§5.4), through `DownMarks.mark`. Two
  exceptions: `ModelMissing` from the `:models` check, because some gateways don't list every model
  they serve, and checks of one capability.
- **No migration.** Rates use `llm_usages.metadata`; agreement uses `ai_comparisons`.

## Tests

- **Checks:** one job per routed model; the endpoint's timeout and headers are used; separate chat and
  PDF models are each checked on their own endpoint; a model checked under a minute ago is skipped; an
  agent gets no chat turn; a declared window above the server's warns.
- **Marks:** a failed reachability check marks the route down; an unlisted model doesn't; unreadable
  Redis means up.
- **Rates:** failover, escalation and an unusable answer on the last route are each recorded;
  `Preempted` isn't counted.
- **Workers:** different digests warn and name both; a stopped worker disappears; two workers on one
  local host warn only with chat first on.
- **Status and banner:** each reason has words; no banner for `:not_configured`; members never see it;
  dismissing lasts for the session; the page makes no AI request.
- **`ai_diagnostics_test`:** fill every secret field with a marker and assert none appears.
- **Rewritten:** `system_health_controller_test`, `ai_health_test`, `probe_test`, `probe_job_test`,
  `worker_ai_health_test` and the system health system test.

## Verification

- `TZ=UTC bin/rails test` (full suite), the AI system tests, `bin/rubocop`,
  `bundle exec erb_lint --lint-all`, `npx biome check`, `bin/brakeman`.
- On sure-dev:
  - run checks with llama.cpp, Ollama, Kilo and OpenClaw configured;
  - stop Ollama and confirm the mark, the Documents row and the banner, then that they clear;
  - paste the diagnostics and look for host names and keys.

## Size (guide: ~1,000–3,000 new production lines)

| Part | Lines |
|---|---|
| Checks per model, capabilities, context window | ~350 |
| `Ai::Health`, page and controller | ~600 |
| Rates and agreement | ~200 |
| Worker labels, gates, tracing | ~150 |
| Diagnostics | ~150 |
| Row status and banner | ~150 |
| **Total** | **≈1,600** (and ~1,000 deleted) |

One PR, not split if it ends up larger (user call 3).

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 8a |
|---|---|
| Health probes as jobs, using each endpoint's timeout (§13), keeping "Run checks again" and "opening a tab triggers nothing" | One `Ai::ProbeJob` per model on the endpoint's timeout; opening the page calls no model. The 60-second cache becomes the shortest gap between two checks (user call 2) |
| One worker per local host (§11) | The page shows AI threads per worker and warns when two would each gate one host |
| #4237's health signals on the lane queues | Unchanged: `SidekiqHealth` still reports unpolled AI queues; the page adds queue depths |
| Shadow agreement for the operator: totals only (§8.2, 7e call 2) | Counts by model pair and confidence band |
| RubyLLM | The checks go through the transports, which already use it. Rates come from Sure's `llm_usages`, not RubyLLM's ledger |

## Known limits and follow-ups

- A down mark lasts 60 s, so with no traffic the banner clears before the server is back.
- The Tracing panel reads the web process's variables; the workers' labels show only their mode.
- "Run checks" sends small paid requests to cloud models, one per declared capability.
- **Usage pages and prompts** move under `/settings/ai` in 8b.
- **Translations:** English only here.
