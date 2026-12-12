# PR 7c: A family's own keys and models (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §4.2 ("A family's own
keys and models"), §5.3, §5.4, §5.5, §6 and §19 item 7c, and
[`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md). Register rows: "A family's own key"
and "Per-family cost caps" in [`rubyllm-spike-report.md`](rubyllm-spike-report.md).
**Status** (2026-12-12): planned, not started. Branch `feat/ai-family-keys`, worktree
`~/src/sure-ai-7c`, test database `sure_test_ai_7c`. It is stacked on 7b
(`feat/ai-instance-pages`), at the top of stack #6292. Issues #3037, #4776 and #5837 ask for it.
Code references are to RubyLLM 2.2.3.

## Outcome

A household uses its own provider account, billed to it and with a spending cap, without asking
the super admin. This replaces #4776's family provider settings.

## Done when (§19 7c)

- [ ] A family's key is used for that family's calls only.
- [ ] The family's models come first. With `ai_instance_models` off, a failed call never reaches
      the instance's keys or a local server.
- [ ] A key-less paid endpoint is marked down once and then skipped, for every family without a
      key of its own.
- [ ] The monthly cost cap stops calls once it is reached (`:cost_cap_reached`). They aren't
      retried on the endpoint's own key.
- [ ] A key is never shown back.
- [ ] One family's 429 or 401 doesn't mark another family's key down.
- [ ] Saving a key queues a probe on an AI worker. The result arrives by Turbo Stream, and the web
      never calls a model.
- [ ] `llm_usages.family_key` records who paid for each call.
- [ ] `embed` is untouched (user call below).
- [ ] An endpoint deleted by a reload or on 7b's page deletes its family keys and models, and says
      how many.

## Design

```mermaid
flowchart TD
  R["Ai::Router#resolve(feature)"] --> E{"feature routes to embed?"}
  E -->|"yes (until 7e)"| I["instance route only"]
  E -->|"no"| FM["family models, in their order, on the family's key"]
  FM --> ON{"families.ai_instance_models?"}
  ON -->|"on"| IR["then the instance route; entries on an endpoint the family has a key for use that key"]
  ON -->|"off"| X["nothing more"]
  IR --> CAP["keyed: drop entries on a family key over its monthly cap"]
  X --> CAP
  CAP -->|"none left and some capped"| CC[":cost_cap_reached"]
  CAP --> PLAN["Ai::Plan → Sequencer, DownMarks per credential"]
```

```mermaid
sequenceDiagram
  participant FA as family admin
  participant K as Settings::Ai::KeysController
  participant DB as ai_endpoint_credentials
  participant J as Ai::KeyProbeJob (ai_interactive)
  participant P as AiHealth::Probe
  FA->>K: PATCH /settings/ai/keys (key, cap, models)
  K->>DB: save (encrypted); "checking…"
  K->>J: perform_later(credential_id) — no key in Redis
  J->>P: llm check on the endpoint with the family key
  J->>DB: check_result, checked_at
  J-->>FA: Turbo Stream replace of the endpoint's row
```

### Schema (one migration, current Rails version; schema.rb hand-edited, never run here)

| Table or column | Columns |
|---|---|
| `ai_endpoint_credentials` | `family_id` (fk), `ai_endpoint_id` (fk, `on_delete: :cascade`), `api_key` (text, encrypted), `monthly_cost_cap` (decimal 10,2, null: no cap), `check_result` (string, null), `checked_at`; unique `[family_id, ai_endpoint_id]` |
| `ai_family_models` | `family_id` (fk), `ai_endpoint_id` (fk, cascade), `name`, `position`; unique `[family_id, ai_endpoint_id, name]` |
| `families.ai_instance_models` | boolean, default `true`, null false |
| `llm_usages.family_key` | boolean, default `false`, null false; index `[family_id, provider, created_at] where family_key` for the cap |

### Routing

`Family::AiSettings#ai_routes_for(feature, config:)` builds the family's route. `Ai::Router`
calls it in place of `config.routes_for`, and uses the instance route when there is no family
(evals, system calls).

- **Family models** become `Ai::Route`s on the family's key. Their capabilities come from
  RubyLLM's registry entry, in one mapping constant:
  - `function_calling` → `tools`
  - `vision` and `streaming` keep their names
  - `structured_output` keeps its name
  - `reasoning` → `thinking`
  - a `pdf` input → `documents`
  - an `embeddings` output → `embedding`

  The router's existing `capable` line drops them where a feature needs more.
- **Instance entries** on an endpoint the family holds a key for use that key. This is §4.2's
  "an Anthropic key only → haiku on the family's key".
- **`Ai::Route` gains `family_key`** (boolean). It goes into `to_event`, so `UsageSubscriber`
  writes `llm_usages.family_key`. `Ai::Config::Endpoint` gains no member, so the config
  structure and its digest are unchanged.
- **The cap is the router's `keyed` line.**
  - One grouped query per resolve gives the month's `estimated_cost` per endpoint on family keys.
    `llm_usages.provider` already holds the endpoint name.
  - An entry on a capped key is dropped, never swapped for the endpoint's own key.
  - It is checked before the call, so it can overshoot by one call or batch, and it counts only
    priced models (register row).
- **Down marks need no change.** `Ai::DownMarks.credential` already digests the URL, key and
  headers:
  - A family key gets its own key and model marks.
  - Every key-less family shares the empty key's mark, so a paid endpoint's 401 or 402 marks it
    once and every family without a key skips it.
  - The tests pin this.
- **No global stamp bump.** Family keys and models are family data, read per resolve. They are
  not part of the `Ai::Config` snapshot, so a family saving a key doesn't make every process
  rebuild it. This replaces §4.6's line that `AiEndpointCredential` bumps the stamp.

### The keys page (`/settings/ai/keys`, family admins)

- **Which endpoints.** One row per cloud endpoint that isn't an agent. Rows are listed even when
  the family can't add a key, so the admin sees what the instance offers.
- **Key fields.** The own-key field (masked) shows when the admin doesn't manage the instance, or
  the endpoint has no key of its own (§6). The monthly cap in US dollars sits next to it.
- **Check status:** "Checking…", "Working", or the failure in words.
- **Model picker.** It lists the registry's models for the endpoint's RubyLLM provider that have a
  price and the capabilities some non-`embed` feature needs. Models can be added, removed and
  ordered.
- **No registry models.** An endpoint with no registry models (a custom gateway URL) says:
  "Only models RubyLLM prices can be added here. Ask your super admin to add others."
- **The instance switch.** "Use the instance's models after ours" (`ai_instance_models`). With it
  off and no family models, the page warns that nothing will run.
- **Key-less endpoints.** An endpoint whose key-less credential is marked down says "Add your own
  key to use this endpoint".

### Code

| Piece | File |
|---|---|
| Models | `app/models/ai_endpoint_credential.rb`, `app/models/ai_family_model.rb` |
| Family's route, cap totals | `app/models/family/ai_settings.rb` (`ai_routes_for`, `ai_key_spend`) |
| Router `keyed` line, `:cost_cap_reached` | `app/models/ai/router.rb`, `Ai::Availability` messages |
| Registry lookup and capability mapping | `app/models/ai/model_registry.rb` (`priced_models_for(endpoint)`) |
| Probe job and broadcast | `app/jobs/ai/key_probe_job.rb`, `AiHealth::Probe#llm` with the credential |
| Usage | `Ai::Route#to_event`, `Ai::Instrumentation::UsageSubscriber` |
| Page | `app/controllers/settings/ai/keys_controller.rb`, `app/views/settings/ai/keys/**`, nav entry |
| Endpoint deletion count | `Ai::ConfigLoader.write_tables` (log + `DebugLogEntry`), 7b's endpoint delete dialog |

## User calls (@josh-sanders, 2026-12-12)

- **`embed` stays on the instance's route and key until 7e.**
  - Family keys and family models serve every feature except `embed`, and the features that use
    its route: document search, and the OpenAI vector store.
  - §5.5's rule needs a family admin to confirm moving or deleting indexed copies, and that screen
    is 7e's. A family embedding model with other dimensions would also break pgvector before 7e's
    dimension check.
  - 7e turns family keys and models on for `embed`.
- **Endpoint removal deletes, and says so.** This is the call §19 left for when 7c is built.
  - An endpoint deleted by a reload (renamed or dropped in `AI_CONFIG`) or on 7b's page deletes
    every family key and model on it, as §4.4 says.
  - The loader logs, and writes a `DebugLogEntry` naming the endpoint and how many families lost
    keys or models.
  - 7b's delete dialog names that count before the super admin confirms.
  - Retiring endpoints was rejected: it needs a retired state in the tables, the loader and every
    page.
- **Carried over from the redesign:**
  - Key-less calls are sent.
  - Family models must be in the registry with a price, so only a super admin adds local models.
  - With `ai_instance_models` off there is no fallback to the instance.
  - There is a cap on own keys only.
  - Family keys are never in the config or the export.

## Technical calls

- **The probe job takes the credential id, never the key**, so no secret reaches Redis. It runs
  on `ai_interactive` (an AI worker) and checks the endpoint's first route model, else the
  family's first model on that endpoint. Its result is stored on the credential and broadcast to
  `[family, :ai_keys]`.
- **Credentials live on the instance endpoint row** (`ai_endpoint_id`). Endpoints are upserted by
  name (7a), so a reload that keeps the name keeps every family key.
- **The registry lookup uses the endpoint's RubyLLM provider slug.** That is `openai`,
  `anthropic`, `openrouter`, `gemini` or `mistral`, and so on. A compatible endpoint with a
  custom URL has no registry models, which is a known limit.
- **One family can't use another's key.** `AiEndpointCredential` is reached only through
  `Current.family`, and the router reads only `@family`'s.

## Tests

- **§4.2's route table.** `Family::AiSettings` tests reproduce its four rows exactly
  (`[anthropic/haiku, kilo/free, openrouter/free]` with no key on haiku).
- **Router:**
  - The cap drops capped entries and resolves `:cost_cap_reached` when none are left.
  - `embed` and document search ignore family keys and models.
  - With no family, the instance route is used.
- **Sequencer and failover** (the spike's `failover_test` row):
  - With `ai_instance_models` off, a family-key failure stops at the family's last model and never
    sends to an instance key or a local endpoint.
  - With it on, it continues.
- **Down marks:**
  - A 429 on family A's key leaves family B's key and the instance key up.
  - A key-less 401 marks once, then is skipped by a job for every key-less family. A family with a
    key is unaffected.
- **Usage:** `family_key` is recorded true on a family key and false otherwise.
- **Controller:**
  - Family admins only.
  - The key is masked, and a masked submit keeps it.
  - Fields show according to §6's own-key rule.
  - A model the registry doesn't price is refused.
  - Another family's credential id is not found.
- **Job:** it probes with the family key, stores the result and broadcasts the stream. No key is
  in the job arguments.
- **Loader:** dropping an endpoint deletes its credentials and family models, and logs the count.
- **System test:** a family admin adds a key, sees "Checking…" then "Working", adds a model and
  turns the instance models off.

## Size (guide: ~1,000–3,000 new production lines)

| Part | Estimate |
|---|---|
| Migration, two models, `Family::AiSettings` additions | ~250 |
| Router `keyed` line, `Ai::Route#family_key`, usage | ~120 |
| Registry lookup and capability mapping | ~80 |
| Probe job and broadcast | ~100 |
| Keys controller, views, nav, locale | ~650 |
| **New production lines** | **~1,200** |

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7c |
|---|---|
| A family's own key fails over only to its own keys when `ai_instance_models` is off | The router builds the family's route without the instance route; sequencer test |
| Per-family cost caps only on a family's own key (was PR 9; moved to 7c by the 2026-12-08 call) | `monthly_cost_cap`, checked before the call |
| Down marks: the smallest thing proved broken (server, key, model) | Unchanged; the credential digest makes each family key its own mark |
| Usage from `usage.ruby_llm` events, one row per request | Plus `family_key` |
| No RubyLLM `with_fallbacks` inside an entry | None added |
| RubyLLM registry: a retired model may still be listed | The probe on save catches a model the provider no longer serves; `ModelMissing` marks it down |
| RubyLLM `Models#by_provider`, `Model::Info#pricing` (2.2.3) | Used for the picker. Commit 5c4672b4a on `main` (bare aliases across providers) may add matches on upgrade |
| RubyLLM context per transport | `Ai::Transport.for(endpoint)` builds a transport per call, so a family key gets its own `RubyLLM.context`; nothing is cached across keys |

## Known limits and follow-ups

- **`embed`:** family keys and models wait for 7e.
- **Custom gateway URLs:** a family can't add models on one (no registry entries). The super
  admin adds them to the instance route instead.
- **The cap:** it is in US dollars as `estimated_cost` records, can overshoot by one call or batch,
  and ignores unpriced calls.
- **Blocking endpoints and members:** families can't yet do either (PR 9).
- **#4776:** close it, or point it here, when 7c lands (show the comment to the user first).
